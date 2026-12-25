using System.Buffers;
using System.Runtime.CompilerServices;
using FFmpeg.AutoGen;
using SkiaSharp;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Captions;
using VoxClip.Media.Ffmpeg;
using VoxClip.Media.VoiceLab;

namespace VoxClip.Media.Pipeline;

/// <summary>The single preview/export BGRA compose path; architecture §6.3.5 and §6.4.</summary>
public sealed class FrameComposer : IFrameComposer
{
    private readonly ICaptionRasterizer rasterizer;
    private readonly string? sharedRoot;
    private readonly ThreadLocal<ScaleState> state = new(() => new());
    private readonly Dictionary<ComposeSnapshot, VoiceLabDisclosureOverlay> disclosures = new(ReferenceEqualityComparer.Instance);
    private readonly ConditionalWeakTable<ClipEffectsRenderInput, EffectFrames> effectFrames = new();
    // Screen recordings by their layers' identity (data folder, project, assets): snapshots that only change captions share one copy.
    private readonly Dictionary<string, (IVideoLayerFrames Frames, int Count)> demos = new(StringComparer.Ordinal);
    private readonly Func<ContextDemoRenderLayers, IVideoLayerFrames> openDemo;
    private readonly Dictionary<ComposeSnapshot, IVideoLayerFrames> footage = new(ReferenceEqualityComparer.Instance);
    private readonly Func<IReadOnlyList<FootageRenderLayer>, IVideoLayerFrames> openFootage;
    /// <summary>Use the platform caption rasterizer for every frame.</summary>
    public FrameComposer() : this(SharedResources.ResolveRoot()) { }
    private FrameComposer(string sharedRoot) : this(new SkiaCaptionRasterizer(sharedRoot), sharedRoot) { }
    internal FrameComposer(ICaptionRasterizer rasterizer, string? sharedRoot = null, Func<ContextDemoRenderLayers, IVideoLayerFrames>? openDemo = null,
        Func<IReadOnlyList<FootageRenderLayer>, IVideoLayerFrames>? openFootage = null)
    {
        this.rasterizer = rasterizer; this.sharedRoot = sharedRoot;
        this.openDemo = openDemo ?? (layers => ContextDemoFrames.Open(layers, CancellationToken.None));
        this.openFootage = openFootage ?? (layers => new FootageFrames(layers));
    }

    private static string? DemoKey(ComposeSnapshot? snapshot) => snapshot?.ContextDemo is { } layers
        ? string.Join('\n', [layers.DataRoot, layers.Input.ProjectId, .. layers.Input.Assets.Select(asset => asset.Id + ":" + asset.Sha256 + ":" + asset.ByteSize)])
        : null;

    /// <summary>Opens what composing <paramref name="snapshot"/>'s frames needs: its screen recordings (checked and copied) and its
    /// Voice Lab disclosure. Pair with <see cref="ReleaseSnapshot"/>.</summary>
    internal void PrepareSnapshot(ComposeSnapshot snapshot)
    {
        if (DemoKey(snapshot) is { } key)
        {
            lock (demos)
            {
                if (demos.TryGetValue(key, out var shared)) demos[key] = (shared.Frames, shared.Count + 1);
                else demos[key] = (openDemo(snapshot.ContextDemo!), 1);
            }
        }
        try
        {
            if (snapshot.Footage.Count > 0)
                lock (footage) footage.Add(snapshot, openFootage(snapshot.Footage));
            PrepareDisclosureOverlay(snapshot);
        }
        catch { ReleaseSnapshot(snapshot); throw; }
    }

    private void ReleaseDemo(ComposeSnapshot? snapshot)
    {
        if (DemoKey(snapshot) is not { } key) return;
        lock (demos)
        {
            if (!demos.TryGetValue(key, out var shared)) return;
            if (shared.Count > 1) { demos[key] = (shared.Frames, shared.Count - 1); return; }
            demos.Remove(key);
            shared.Frames.Dispose();
        }
    }

    private void PrepareDisclosureOverlay(ComposeSnapshot snapshot)
    {
        if (snapshot.VoiceLab is not { Prepared.OutputPlan.RequiresSyntheticRendering: true } input) return;
        var blocks = new List<VoiceLabDisclosureCaptionBlock>();
        if (snapshot.Captions is { } captions)
        {
            var x = snapshot.Output.Size.Width / (double)captions.Frame.Width;
            var y = snapshot.Output.Size.Height / (double)captions.Frame.Height;
            foreach (var page in captions.Pages)
            {
                if (page.End <= page.Start) continue;
                var visual = page.Visual;
                var block = page.Block;
                var bounds = SKRect.Union(
                    new SKRect((float)(visual.X * x), (float)(visual.Y * y),
                        (float)((visual.X + visual.Width) * x), (float)((visual.Y + visual.Height) * y)),
                    new SKRect((float)(block.X * x), (float)(block.Y * y),
                        (float)((block.X + block.Width) * x), (float)((block.Y + block.Height) * y)));
                blocks.Add(new(page.Start, page.End, bounds));
            }
        }
        var font = Path.Combine(SharedResources.ResolveRoot(), "fonts", "dm-sans", "DMSans-Bold.ttf");
        var overlay = new VoiceLabDisclosureOverlay(input.Prepared.Disclosure, snapshot.Output.Size.Width,
            snapshot.Output.Size.Height, font, blocks);
        lock (disclosures)
        {
            if (!disclosures.TryAdd(snapshot, overlay))
            {
                overlay.Dispose();
                throw new InvalidOperationException("The disclosure snapshot is already prepared.");
            }
        }
    }

    internal void ReleaseSnapshot(ComposeSnapshot? snapshot)
    {
        if (snapshot is null) return;
        ReleaseDemo(snapshot);
        lock (footage)
            if (footage.Remove(snapshot, out var frames)) frames.Dispose();
        lock (disclosures)
            if (disclosures.Remove(snapshot, out var overlay)) overlay.Dispose();
    }

    /// <summary>The screen recording or generated still placed over <paramref name="editedTime"/>, if any, in place of the scaled source
    /// picture (Mac FrameCompositor: after the source's orientation and crop, before the look, Ask Claude's effects and the clip's motion);
    /// with <paramref name="ownPicture"/>, the creator's own picture instead, drawn whole over the finished frame (after the look, the
    /// motion, the footage and the finish, before titles, captions and the disclosure, review 2c). It keeps its own orientation: the
    /// clip's flip and quarter turns never reach it (design §6.9).</summary>
    internal void DrawContextDemo(PixelBuffer output, ComposeSnapshot snapshot, double editedTime, bool forPreview, CancellationToken ct,
        bool ownPicture = false)
    {
        if (snapshot.ContextDemo?.At(editedTime) is not { } layer) return;
        var whole = snapshot.ContextDemo.Input.Assets.FirstOrDefault(asset => asset.Id == layer.AssetId) is { } placed
            && ContextDemoOwnPicture.IsPicture(placed.Target);
        if (whole != ownPicture) return;
        IVideoLayerFrames frames;
        lock (demos)
            frames = demos.TryGetValue(DemoKey(snapshot)!, out var shared) ? shared.Frames
                : throw new InvalidOperationException("Prepare the context demo before composing frames.");
        var (frame, rotation) = frames.Read(layer.AssetId, layer.SourceTime, ct);
        // The creator's own picture shows whole, never cropped (doc/spec/context-demo.md, "Your own picture").
        ContextDemoPicture.Fill(frame, rotation, output, forPreview, ct, whole);
    }

    private void DrawFootage(PixelBuffer output, ComposeSnapshot snapshot, double editedTime, bool forPreview, CancellationToken ct,
        ClipEffectRect? crop, MotionCropTransform motion)
    {
        if (snapshot.Footage.FirstOrDefault(layer => layer.EditedStart <= editedTime && editedTime < layer.EditedEnd) is not { } layer) return;
        var speed = snapshot.Speed;
        var opacity = MusicMix.FadeFactor(editedTime - layer.EditedStart, layer.EditedEnd - layer.EditedStart,
            layer.Entry.FadeInSeconds ?? 0, layer.Entry.FadeOutSeconds ?? 0);
        if (opacity <= 0) return;
        ClipEffectRect? placement = null;
        if (layer.Entry.Region is { } region)
        {
            if (crop is not { } window) return;
            var motionCrop = motion.Crop(1, 1);
            placement = FrameMark.RenderedRegion(region, snapshot.Clip?.Controls, window,
                new(motionCrop.X, motionCrop.Y, motionCrop.Width, motionCrop.Height));
            if (placement is null) return;
        }
        (PixelBuffer Frame, int Rotation) companion;
        lock (footage) companion = footage[snapshot].Read(layer.Path, layer.SourceTime(editedTime, speed), ct);
        DrawBlended(output, opacity, frame =>
        {
            if (placement is { } box)
            {
                var left = (int)Math.Floor(box.X * frame.Width);
                var topPixel = (int)Math.Floor(box.Y * frame.Height);
                var width = Math.Min(frame.Width - left, (int)Math.Ceiling(box.Width * frame.Width));
                var height = Math.Min(frame.Height - topPixel, (int)Math.Ceiling(box.Height * frame.Height));
                if (width > 0 && height > 0)
                    ContextDemoPicture.Fill(companion.Frame, companion.Rotation,
                        new(frame.Pixels[(topPixel * frame.Stride + left * 4)..], width, height, frame.Stride), forPreview, ct);
                return;
            }
            if (layer.Entry.Kind != "videoStack" || frame.Height < 2)
            {
                ContextDemoPicture.Fill(companion.Frame, companion.Rotation, frame, forPreview, ct);
                return;
            }
            var bottomHeight = frame.Height / 2;
            var topHeight = frame.Height - bottomHeight;
            var topLength = topHeight * frame.Stride;
            var top = new PixelBuffer(frame.Pixels[..topLength], frame.Width, topHeight, frame.Stride);
            var bottom = new PixelBuffer(frame.Pixels[topLength..], frame.Width, bottomHeight, frame.Stride);
            ContextDemoPicture.Fill(frame, 0, top, forPreview, ct);
            ContextDemoPicture.Fill(companion.Frame, companion.Rotation, bottom, forPreview, ct);
        });
    }

    private static void DrawBlended(PixelBuffer output, double opacity, Action<PixelBuffer> draw, Action<PixelBuffer>? backdrop = null)
    {
        if (opacity >= 1) { draw(output); return; }
        if (opacity <= 0) { backdrop?.Invoke(output); return; }
        var scratch = ArrayPool<byte>.Shared.Rent(output.Pixels.Length);
        try
        {
            var layer = output with { Pixels = scratch.AsMemory(0, output.Pixels.Length) };
            output.Pixels.CopyTo(layer.Pixels);
            draw(layer);
            backdrop?.Invoke(output);
            var target = output.Pixels.Span;
            var source = layer.Pixels.Span;
            for (var row = 0; row < output.Height; row++)
                for (var index = row * output.Stride; index < row * output.Stride + output.Width * 4; index++)
                    target[index] = (byte)Math.Round(target[index] + (source[index] - target[index]) * opacity);
        }
        finally { ArrayPool<byte>.Shared.Return(scratch); }
    }

    /// <inheritdoc />
    public void Compose(PixelBuffer decoded, PixelBuffer output, ComposeSnapshot snapshot, double editedTime, bool forPreview, CancellationToken ct)
        => Compose(decoded, output, snapshot, editedTime, forPreview, null, ct);

    /// <summary>As <see cref="Compose(PixelBuffer, PixelBuffer, ComposeSnapshot, double, bool, CancellationToken)"/>, reporting a preview's
    /// failed or degraded frames to <paramref name="failures"/> (design.md §5.4.4 g). In preview, a caption or title that can't be drawn is
    /// left out of the frame; a missing disclosure, context-demo frame or other failure still fails the frame, marked with its reason. An
    /// export (<paramref name="forPreview"/> false) fails exactly as before.</summary>
    internal unsafe void Compose(PixelBuffer decoded, PixelBuffer output, ComposeSnapshot snapshot, double editedTime, bool forPreview,
        PreviewFrameFailures? failures, CancellationToken ct, bool pictureOnly = false, bool renderedVoicePicture = false, int? sourceRotation = null,
        FrameStill still = default, StoryPictureFrames? story = null, StoryPictureSide? storySide = null)
    {
        ct.ThrowIfCancellationRequested();
        Validate(decoded); Validate(output);
        // Callers that decode pass the rotation of the recording they read; the rest infer it from the edited time.
        var recording = renderedVoicePicture ? null : snapshot.RecordingAtTime(snapshot.Timeline.SourceTime(editedTime));
        var rotation = renderedVoicePicture ? 0 : sourceRotation ?? recording?.RotationDegrees
            ?? snapshot.Media.Video?.RotationDegrees ?? 0;
        var controls = snapshot.Clip?.Controls;
        byte[]? normalized = null;
        byte[]? oriented = null;
        byte[]? turned = null;
        try
        {
            var recordingKey = (storySide is null ? recording?.ContentKey : storySide.RecordingKey) ?? snapshot.PrimaryRecordingKey;
            var choice = recordingKey is null ? null : snapshot.RecordingLogChoices.GetValueOrDefault(recordingKey);
            var conversion = renderedVoicePicture ? null : RecordingLogChoice.Resolve(choice, decoded.CameraLogProfile, snapshot.DLogMLut);
            if (conversion is not null)
            {
                var length = checked(decoded.Stride * decoded.Height);
                normalized = ArrayPool<byte>.Shared.Rent(length);
                var pixels = normalized.AsMemory(0, length);
                decoded.Pixels[..length].CopyTo(pixels);
                decoded = new PixelBuffer(pixels, decoded.Width, decoded.Height, decoded.Stride);
                ClipPicture.NormalizeCameraLog(decoded, conversion, ct, snapshot.LutDataRoot);
            }
            if (rotation != 0)
            {
                var width = rotation is 90 or 270 ? decoded.Height : decoded.Width;
                var height = rotation is 90 or 270 ? decoded.Width : decoded.Height;
                oriented = ArrayPool<byte>.Shared.Rent(checked(width * height * 4));
                Rotate(decoded, oriented, rotation, width, ct);
                decoded = new(oriented.AsMemory(0, width * height * 4), width, height, width * 4);
            }
            // The clip's flip and quarter turns act on the oriented source before the frame's crop, so every shape fills.
            if (ClipPicture.Orients(controls))
            {
                var (width, height) = ClipPicture.OrientedSize(decoded.Width, decoded.Height, controls);
                turned = ArrayPool<byte>.Shared.Rent(checked(width * height * 4));
                ClipPicture.Orient(decoded, turned, controls!, ct);
                decoded = new(turned.AsMemory(0, width * height * 4), width, height, width * 4);
            }
            var crop = ExportPresets.CenterCrop(new(decoded.Width, decoded.Height), new(output.Width, output.Height), snapshot.Output.PreserveSource);
            // "9:16 follows your face" (ADR-R48 part 2): the 9:16 and 1:1 crops centre on the clip's measured face.
            var part = storySide is not null ? storySide.Reframe : snapshot.Clip?.PartReframeAt(snapshot.Timeline.SourceTime(editedTime));
            crop = ClipFaceCrop.Centered(crop, decoded.Width, decoded.Height, controls, (double)output.Width / output.Height, part);
            if (!renderedVoicePicture) crop = VideoCrop(snapshot, crop, decoded.Width, decoded.Height, editedTime);
            var left = (int)Math.Floor(crop.X);
            var top = (int)Math.Floor(crop.Y);
            var widthCrop = Math.Clamp((int)Math.Round(crop.Width), 1, decoded.Width - left);
            var heightCrop = Math.Clamp((int)Math.Round(crop.Height), 1, decoded.Height - top);
            if (still.MarkGeometry is { } geometry && storySide is null)
            {
                var framed = new ClipEffectRect((double)left / decoded.Width, (double)top / decoded.Height,
                    (double)widthCrop / decoded.Width, (double)heightCrop / decoded.Height);
                var motion = MotionFor(snapshot, snapshot.Timeline.SourceTime(editedTime), forPreview, framed);
                var window = motion.Crop(1, 1);
                geometry(controls, new((left + widthCrop * window.X) / decoded.Width, (top + heightCrop * window.Y) / decoded.Height,
                    widthCrop * window.Width / decoded.Width, heightCrop * window.Height / decoded.Height));
            }
            var scaling = state.Value!;
            var key = (widthCrop, heightCrop, output.Width, output.Height, forPreview);
            if (scaling.Key != key)
            {
                scaling.Handle?.Dispose();
                scaling.Handle = NativeHandle.Own(ffmpeg.sws_getContext(widthCrop, heightCrop, AVPixelFormat.AV_PIX_FMT_BGRA,
                    output.Width, output.Height, AVPixelFormat.AV_PIX_FMT_BGRA,
                    (int)(forPreview ? SwsFlags.SWS_BILINEAR : SwsFlags.SWS_LANCZOS), null, null, null), NativeKind.Scale);
                scaling.Key = key;
            }
            using var sourceMemory = decoded.Pixels.Pin();
            using var outputMemory = output.Pixels.Pin();
            var source = new byte_ptrArray4(); source[0] = (byte*)sourceMemory.Pointer + top * decoded.Stride + left * 4;
            var sourceStride = new int_array4(); sourceStride[0] = decoded.Stride;
            var target = new byte_ptrArray4(); target[0] = (byte*)outputMemory.Pointer;
            var targetStride = new int_array4(); targetStride[0] = output.Stride;
            Native.Check(ffmpeg.sws_scale((SwsContext*)scaling.Handle!.Pointer, source, sourceStride, 0, heightCrop, target, targetStride), "Crop and scale video");
            if (story is not null)
            {
                var rawPicture = snapshot with { ContextDemo = null };
                var count = checked(output.Stride * output.Height);
                var data = ArrayPool<byte>.Shared.Rent(count);
                try
                {
                    var other = new PixelBuffer(data.AsMemory(0, count), output.Width, output.Height, output.Stride);
                    Compose(story.Outgoing.Frame, output, rawPicture, editedTime, forPreview, failures, ct, pictureOnly: true,
                        sourceRotation: story.Outgoing.Rotation, storySide: story.Outgoing);
                    Compose(story.Incoming.Frame, other, rawPicture, editedTime, forPreview, failures, ct, pictureOnly: true,
                        sourceRotation: story.Incoming.Rotation, storySide: story.Incoming);
                    StoryPictureFrames.Composite(output, other, story.Kind, story.Progress);
                }
                finally { ArrayPool<byte>.Shared.Return(data); }
            }
            try { DrawContextDemo(output, snapshot, editedTime, forPreview, ct); }
            catch (Exception exception) { PreviewFrameFailures.Failed(failures, forPreview, PreviewFailureReason.DemoFrame, exception); throw; }
            if (!pictureOnly)
            {
                FinishClipFrame(output, snapshot, editedTime, decoded.Width, decoded.Height, new(left, top, widthCrop, heightCrop), ct, forPreview, failures, still);
                if (!still.BeforeGrade) DrawOverlays(output, snapshot, editedTime, forPreview, failures, ct);
            }
        }
        finally
        {
            if (normalized is not null) ArrayPool<byte>.Shared.Return(normalized);
            if (oriented is not null) ArrayPool<byte>.Shared.Return(oriented);
            if (turned is not null) ArrayPool<byte>.Shared.Return(turned);
        }
    }

    /// <summary>The captions, then the Voice Lab disclosure, over the finished frame. In preview with <paramref name="failures"/>, a caption
    /// band that can't be drawn is left out and reported (<c>resources</c> when the bundled files are missing, otherwise
    /// <c>caption-layout</c>); an export fails with it. The disclosure is never left out: a frame that can't carry it fails, reported as
    /// <c>disclosure</c> in preview.</summary>
    internal void DrawOverlays(PixelBuffer output, ComposeSnapshot snapshot, double editedTime, bool forPreview, PreviewFrameFailures? failures,
        CancellationToken ct)
    {
        if (snapshot.Captions is { } captions)
        {
            try { rasterizer.Draw(new(captions, editedTime, false, output.Width / (double)captions.Frame.Width), output, ct); }
            catch (Exception exception) when (forPreview && failures is not null && exception is not OperationCanceledException)
            {
                failures.Report(exception is FileNotFoundException or DirectoryNotFoundException or VoxClipException { Code: VoxClipErrorCode.SharedResourcesMissing }
                    ? PreviewFailureReason.Resources : PreviewFailureReason.CaptionLayout);
            }
        }
        if (snapshot.VoiceLab is { Prepared.OutputPlan.RequiresSyntheticRendering: true })
        {
            try
            {
                lock (disclosures)
                {
                    if (!disclosures.TryGetValue(snapshot, out var overlay))
                        throw new InvalidOperationException("Prepare the Voice Lab disclosure before composing frames.");
                    overlay.Draw(output, editedTime, ct);
                }
            }
            catch (Exception exception) { PreviewFrameFailures.Failed(failures, forPreview, PreviewFailureReason.Disclosure, exception); throw; }
        }
    }

    /// <summary>The clip's color grade, Ask Claude's picture effects and its motion on the scaled frame, before captions (Mac FrameCompositor
    /// order): the picture is graded first with the clip's whole grade (<see cref="ClipGradeRecipe"/>: the Fix, the base look or a
    /// timed colourLook in its place, the adjustments, tone and Amount), so censors cover graded pixels and pointers, titles and
    /// stickers keep their colours; then censors and pointers in picture space through <paramref name="crop"/> of the
    /// <paramref name="pictureWidth"/> × <paramref name="pictureHeight"/> oriented source, at the freeze-held source time; then the
    /// clip's motion cue crops the finished picture (in output coordinates, so a flipped or turned clip zooms where it is seen); then
    /// the companion footage; then the vignette and the rendered frame's grain on the output frame; then titles, lower thirds,
    /// stickers and the progress bar in the output frame, unzoomed and clean. In preview, a title or lower third that can't be drawn is reported to
    /// <paramref name="failures"/> as <c>title</c>; it is left out of the frame either way. A Picture <paramref name="still"/> stops
    /// after the illustration or renders another colour state.</summary>
    internal void FinishClipFrame(PixelBuffer output, ComposeSnapshot snapshot, double editedTime, int pictureWidth, int pictureHeight, RectD crop,
        CancellationToken ct, bool forPreview = false, PreviewFrameFailures? failures = null, FrameStill still = default)
    {
        var clip = snapshot.Clip;
        void OwnPicture()
        {
            try { DrawContextDemo(output, snapshot, editedTime, forPreview, ct, ownPicture: true); }
            catch (Exception exception) { PreviewFrameFailures.Failed(failures, forPreview, PreviewFailureReason.DemoFrame, exception); throw; }
        }
        if (clip is null && snapshot.Footage.Count == 0)
        {
            if (!still.BeforeGrade) OwnPicture();
            return;
        }
        var timeline = snapshot.Timeline;
        var sourceTime = timeline.SourceTime(editedTime);
        var frames = clip?.Effects is { } input ? effectFrames.GetValue(input, key => new EffectFrames(key, sharedRoot)) : null;
        frames?.DrawIllustration(output, sourceTime);
        if (still.BeforeGrade) return;
        var colour = still.Colour ?? clip?.Controls;
        var timedLook = clip?.Effects?.Effects.LastOrDefault(effect => effect.Kind == "colourLook" && effect.Start <= sourceTime && sourceTime < effect.End);
        var baseLook = colour?.Look ?? ClipLook.Original;
        var look = timedLook?.Look switch { "warm" => ClipLook.Warm, "muted" => ClipLook.Muted, "bw" => ClipLook.Bw,
            "original" => ClipLook.Original, _ => baseLook };
        var adjustments = colour?.ColorAdjustments;
        var grade = colour?.ColorGrade;
        var timedReplacesLut = ImportedLutLibrary.IsId(grade?.Preset) && timedLook?.Look is "warm" or "muted" or "bw" or "original";
        var timedGrade = timedReplacesLut ? grade! with { Preset = null } : grade;
        void Grade(PixelBuffer frame, ClipLook value, ClipColorGrade? colorGrade) =>
            ClipPicture.Grade(frame, new ClipGradeRecipe(value, adjustments, colorGrade), ct, snapshot.LutDataRoot);
        if ((look != baseLook || timedReplacesLut) && timedLook is { } effect && (effect.FadeInSeconds.HasValue || effect.FadeOutSeconds.HasValue))
            DrawBlended(output, effect.ExplicitFadeOpacityAt(sourceTime), frame => Grade(frame, look, timedGrade), frame => Grade(frame, baseLook, grade));
        else Grade(output, look, timedGrade);
        if (frames is { HasPicture: true }) frames.DrawPicture(output, pictureWidth, pictureHeight, crop, clip!.Effects!.PictureTime(sourceTime), clip.Controls, ct);
        ClipEffectRect? window = pictureWidth > 0 && pictureHeight > 0
            ? new(crop.X / pictureWidth, crop.Y / pictureHeight, crop.Width / pictureWidth, crop.Height / pictureHeight) : null;
        var motion = MotionFor(snapshot, sourceTime, forPreview, window);
        ClipPicture.Motion(output, motion, forPreview, ct);
        try { DrawFootage(output, snapshot, editedTime, forPreview, ct, window, motion); }
        catch (Exception exception) { PreviewFrameFailures.Failed(failures, forPreview, PreviewFailureReason.SourceFrame, exception); throw; }
        // Vignette and grain sit on the output frame (looks spec §5.7): after the motion crop and the footage, so neither zooms and
        // both run on across a cutaway; grain stays out of a screen recording, the vignette covers it.
        var finish = new ClipGradeRecipe(baseLook, adjustments, grade);
        if (finish.HasFinish)
        {
            var hole = snapshot.ContextDemo?.At(editedTime) is null ? null : ClipGrain.DemoHole(output.Width, output.Height, motion, WholeFrame);
            ClipPicture.Finish(output, finish, ClipGrain.FrameHash(RenderedFrameIndex(snapshot, editedTime)), hole, ct);
        }
        OwnPicture();
        if (frames is { HasPicture: true })
        {
            var motionCrop = motion.Crop(1, 1);
            ClipEffectRect? motionWindow = motion.Scale > 1 ? new(motionCrop.X, motionCrop.Y, motionCrop.Width, motionCrop.Height) : null;
            ClipEffectRect? caption = null;
            if (snapshot.Captions is { } track && CaptionEvaluator.PageAt(track, editedTime)?.Visual is { Width: > 0, Height: > 0 } band)
                caption = new(band.X / track.Frame.Width, band.Y / track.Frame.Height, band.Width / track.Frame.Width, band.Height / track.Frame.Height);
            frames.DrawFrame(output, sourceTime, editedTime, timeline.MapTime, ct,
                forPreview && failures is not null ? () => failures.Report(PreviewFailureReason.Title) : null,
                timeline.MapEndTime, window, clip?.Controls, motionWindow, caption);
        }
    }

    /// <summary>Where a context demo sits: today it fills the frame (design §6.9).</summary>
    private static readonly ClipEffectRect WholeFrame = new(0, 0, 1, 1);

    /// <summary>The rendered frame index n = ⌊t·fps + 0.5⌋ of <paramref name="editedTime"/>, with t its rendered time at the clip's
    /// speed (looks spec §5.7): export frame i is index i, a preview frame the nearest export frame, so preview, export and the
    /// cover draw the same grain and a paused frame's grain stands still.</summary>
    internal static uint RenderedFrameIndex(ComposeSnapshot snapshot, double editedTime)
        => ClipGrain.FrameIndex(snapshot.Speed.Rendered(editedTime), snapshot.Output.FrameRate);

    /// <summary>The changed-duration crop for this output time: a zoomed span (Match video's 1.12× crop, a cut's 1.06×
    /// punch-in) crops the aspect crop in around its anchor, as Mac FrameCompositor does. Zoom-1 spans and legacy plans keep
    /// the center crop untouched.</summary>
    private static MotionCropTransform MotionFor(ComposeSnapshot snapshot, double sourceTime, bool forPreview, ClipEffectRect? crop) =>
        snapshot.Clip is { Motion.Count: > 0 } clip && !(forPreview && clip.ReduceMotionInPreview)
            ? MotionCueRendering.Transform(clip.Motion, sourceTime,
                region => crop is { } window ? FrameMark.RenderedRegion(region, clip.Controls, window) : null)
            : MotionCropTransform.Identity;

    internal static RectD VideoCrop(ComposeSnapshot snapshot, RectD crop, int width, int height, double editedTime)
    {
        if (snapshot.VoiceLab is not { Prepared.OutputPlan.RequiresSyntheticRendering: true } input) return crop;
        var span = input.Framing.At(editedTime);
        if (span.Zoom <= 1) return crop;
        // Anchors are on the source as filmed; a flipped or turned clip moves them with the picture.
        var anchor = snapshot.Clip?.Controls is { } controls ? controls.MapAnchor(span.AnchorX, span.AnchorY) : (span.AnchorX, span.AnchorY);
        return VoiceLabVideoFraming.FaceCrop(new(0, 0, width, height), crop, span.Zoom, anchor.Item1, anchor.Item2);
    }

    internal void ReleaseThreadResources() { state.Value?.Handle?.Dispose(); state.Value = new(); }

    private static void Validate(PixelBuffer buffer)
    {
        if (buffer.Width <= 0 || buffer.Height <= 0 || buffer.Stride < checked(buffer.Width * 4) || buffer.Pixels.Length < checked(buffer.Stride * buffer.Height))
            throw new ArgumentException("A BGRA buffer must contain every declared row.");
    }

    private static void Rotate(PixelBuffer source, byte[] target, int rotation, int width, CancellationToken ct)
    {
        var input = source.Pixels.Span;
        for (var row = 0; row < source.Height; row++)
        {
            ct.ThrowIfCancellationRequested();
            for (var column = 0; column < source.Width; column++)
            {
                var outputColumn = rotation switch { 90 => source.Height - row - 1, 180 => source.Width - column - 1, 270 => row, _ => column };
                var outputRow = rotation switch { 90 => column, 180 => source.Height - row - 1, 270 => source.Width - column - 1, _ => row };
                input.Slice(row * source.Stride + column * 4, 4).CopyTo(target.AsSpan((outputRow * width + outputColumn) * 4, 4));
            }
        }
    }

    private sealed class ScaleState
    {
        internal (int, int, int, int, bool) Key;
        internal NativeHandle? Handle;
    }
}
