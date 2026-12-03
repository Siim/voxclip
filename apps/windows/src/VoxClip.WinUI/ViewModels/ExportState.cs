using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.ViewModels;

internal static class VoiceLabDisclosure
{
    internal static bool Contains(Func<Project> snapshot, string? clipId, bool mediaUnavailable = false,
        VoxClip.Core.Domain.VoiceLab.VoiceLabLabelPosition labelPosition = VoxClip.Core.Domain.VoiceLab.VoiceLabLabelPosition.TopLeft)
    {
        if (mediaUnavailable) return true;
        try
        {
            var project = snapshot();
            if (project.SchemaVersion < 3 && project.VoiceLab.Segments.All(segment => !segment.Enabled)) return false;
            var scope = clipId is null ? VoxClip.Core.Domain.VoiceLab.VoiceLabOutputScope.Full : VoxClip.Core.Domain.VoiceLab.VoiceLabOutputScope.Clip(clipId);
            return VoxClip.Core.Domain.VoiceLab.VoiceLabRenderContract.Prepare(project, scope, labelPosition).Disclosure.Required;
        }
        catch (Exception exception) when (exception is not OutOfMemoryException) { return true; }
    }

    internal static string AccessibleName(string name, bool contains) => name + (contains ? ", contains AI-modified speech" : "");
}

internal sealed record ExportRecord(string ProjectId, string TargetId, DateTimeOffset ExportedAt, string PlanFingerprint, string StyleId, ExportAspect Aspect, string OutputPath,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool UsesBatchAspect = false);
internal readonly record struct ExportRowState(ClipExportState State, double? Progress = null)
{
    internal string Label => State switch
    {
        ClipExportState.Exported => "✓ Exported", ClipExportState.ChangedSinceExport => "⚠ Edited since export",
        ClipExportState.Exporting => Progress is { } fraction ? $"Exporting {Math.Clamp((int)Math.Round(fraction * 100), 0, 100)}%" : "Exporting…",
        ClipExportState.Failed => "⚠ Export failed", _ => ""
    };
}
internal static class ExportFingerprint
{
    internal static string TargetId(ExportTarget target) => target is ExportTarget.Clip clip ? clip.Id : "full";
    internal static string For(Project project, ExportTarget target, VoxClip.Core.Domain.VoiceLab.VoiceLabLabelPosition? labelPosition = null)
    {
        // Placed screen recordings (their revision, assets and placements) change the render; without any the hash is unchanged.
        var demo = project.ContextDemo is { Placements.Length: > 0 } document ? JsonSerializer.SerializeToElement(document) : (JsonElement?)null;
        var state = ExportSelection.Scope(EditingEngine.FromProject(project), target);
        var media = ExportRenderInput.Media(project);
        var plan = ExportRenderInput.Plan(media, state);
        var clipId = target is ExportTarget.Clip scoped ? scoped.Id : null;
        var controls = VoxClip.Core.Domain.Clips.ClipControlsRendering.Controls(project, clipId);
        var output = ExportRenderInput.Output(media, project.Export, controls);
        object? voice = null;
        if (project.SchemaVersion >= 3)
        {
            var scope = target is ExportTarget.Clip clip ? VoxClip.Core.Domain.VoiceLab.VoiceLabOutputScope.Clip(clip.Id) : VoxClip.Core.Domain.VoiceLab.VoiceLabOutputScope.Full;
            var prepared = VoxClip.Core.Domain.VoiceLab.VoiceLabRenderContract.Prepare(project, scope, labelPosition ?? VoiceLabSettingsState.LabelPosition(null));
            voice = new
            {
                prepared.OutputPlan, prepared.Disclosure,
                Recipes = prepared.SelectedSegmentRecipes.Select(item => new
                {
                    item.Piece, item.Recipe.Audio, item.Recipe.RoomTone, item.Recipe.Seams,
                    Video = new { item.Recipe.Video.Mode, item.Recipe.Video.SourceStartSample, item.Recipe.Video.SourceEndSample,
                        item.Recipe.Video.OutputSamples, item.Recipe.Video.RetimeFactor, item.Recipe.Video.Zoom, item.Recipe.Video.FaceX, item.Recipe.Video.FaceY },
                    Asset = project.VoiceLab.Assets!.Where(asset => asset.Id == item.Recipe.Audio.AssetId)
                        .Select(asset => new { asset.Sha256, asset.SampleRate, asset.DurationSeconds }).Single()
                }).ToArray()
            };
        }
        // The clip's own caption style (its pick, else the project default) is what renders (design §6.6). With captions off the
        // export builds no caption track, so caption-only inputs cannot change the render.
        project = VoxClip.Core.Domain.Clips.ClipCaptionStyles.Rendered(project, clipId);
        var captionsOn = project.Captions.StyleId != "off";
        // Translated captions replace their words' text (ai.md §18.2); without any the words, and so the hash, are unchanged.
        var captionWords = state is null || !captionsOn ? null : VoxClip.Core.Domain.Captions.CaptionTranslations.Applying(EditingEngine.CaptionWords(state, plan),
            project, clipId, VoxClip.Core.Domain.Effects.ClipEffects.Rendered(project, clipId));
        var input = JsonSerializer.SerializeToElement(new
        {
            Version = 2, project.Media.Source.ContentKey,
            Source = new { media.DurationSeconds, media.OrientedSize, media.Video?.RotationDegrees,
                FrameRate = media.Video?.FrameRate, SampleRate = media.Audio?.SampleRate, Channels = media.Audio?.Channels },
            Plan = plan, CaptionWords = captionWords,
            Language = captionsOn ? state?.Transcript.Language : null,
            Captions = captionsOn ? (object)new { project.Captions.StyleId,
                Overrides = project.Captions.Overrides.ValueKind == JsonValueKind.Undefined ? JsonSerializer.SerializeToElement(new { }) : project.Captions.Overrides,
                Position = VoxClip.Core.Domain.Captions.CaptionEngine.StoredPosition(project.Captions, output.Size) } : new { project.Captions.StyleId },
            project.Export.Quality, Output = output, VoiceLab = voice
        });
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream)) WriteCanonical(writer, input);
        var hash = Convert.ToHexStringLower(SHA256.HashData(stream.ToArray()));
        if (clipId is not null && (project.Media.Footage?.Where(entry => entry.ClipId == clipId).OrderBy(entry => entry.Start).ToArray()) is { Length: > 0 } footage)
            hash = WithLayer(hash, "companion-footage", JsonSerializer.SerializeToElement(footage));
        // A clip's controls and the scope's effects change the render; without them the fingerprint is unchanged.
        var effects = project.ClipEffects.Where(effect => VoxClip.Core.Domain.Effects.ClipEffects.IsCensor(effect.GetProperty("kind").GetString()!) ||
            (effect.GetProperty("clipId").ValueKind == JsonValueKind.String ? effect.GetProperty("clipId").GetString() : null) == clipId).ToArray();
        // The scope's music track mixes under the voice (music.md §4); without music the clip input, and so the hash, is unchanged.
        var music = VoxClip.Core.Domain.Music.MusicProject.Entry(clipId, project);
        // The clip's zoom cues crop its picture (design §6.7); the full video has none.
        var motion = VoxClip.Core.Domain.ContextDemo.MotionCueRendering.For(project, clipId);
        if (controls is null && effects.Length == 0 && music is null && motion.Count == 0) return WithLayer(hash, "context-demo", demo);
        var clipInput = (music, motion.Count) switch
        {
            (null, 0) => JsonSerializer.SerializeToElement(new { Controls = controls, Effects = effects }),
            (_, 0) => JsonSerializer.SerializeToElement(new { Controls = controls, Effects = effects, Music = music }),
            _ => JsonSerializer.SerializeToElement(new { Controls = controls, Effects = effects, Music = music, Motion = motion })
        };
        using var clipStream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(clipStream)) WriteCanonical(writer, clipInput);
        return WithLayer(Convert.ToHexStringLower(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(hash + "\n").Concat(clipStream.ToArray()).ToArray())), "context-demo", demo);
    }
    private static string WithLayer(string hash, string layer, JsonElement? content)
    {
        if (content is not { } value) return hash;
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream)) WriteCanonical(writer, value);
        return Convert.ToHexStringLower(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes($"{hash}\n{layer}\n").Concat(stream.ToArray()).ToArray()));
    }
    private static void WriteCanonical(Utf8JsonWriter writer, JsonElement value)
    {
        if (value.ValueKind == JsonValueKind.Object)
        {
            writer.WriteStartObject();
            foreach (var property in value.EnumerateObject().OrderBy(property => property.Name, StringComparer.Ordinal))
            { writer.WritePropertyName(property.Name); WriteCanonical(writer, property.Value); }
            writer.WriteEndObject();
        }
        else if (value.ValueKind == JsonValueKind.Array)
        { writer.WriteStartArray(); foreach (var item in value.EnumerateArray()) WriteCanonical(writer, item); writer.WriteEndArray(); }
        else value.WriteTo(writer);
    }
}
internal static class ExportProgressText
{
    internal static string Format(int current, int total, double? fraction, double elapsed)
    {
        var text = $"Rendering {current} of {total}";
        if (fraction is not { } progress) return text + "…";
        progress = Math.Clamp(progress, 0, 1);
        text += $" · {(int)Math.Round(progress * 100)}%";
        if (progress > 0 && progress < 1 && elapsed >= 1)
        {
            var remaining = elapsed / progress - elapsed;
            text += $" · about {Math.Max(1, (int)Math.Ceiling(remaining / 60))} min left";
        }
        return text;
    }
}
