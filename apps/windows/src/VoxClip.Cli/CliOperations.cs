using System.CommandLine;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Loudness;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Models;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Speech;
using VoxClip.Media.Audio;
using VoxClip.Media.Captions;
using VoxClip.Media.Ffmpeg;
using VoxClip.Media.Pipeline;
using VoxClip.Media.VoiceLab;
using TranscriptModel = VoxClip.Core.Domain.Transcript.Transcript;

namespace VoxClip.Cli;

internal delegate Task<(Project? Project, MediaInfo Media)> ExportInputReader(string path, CancellationToken ct);
internal delegate Task<ExportResult> ExportPreparer(ExportJob job, IProgress<ExportProgress>? progress, CancellationToken ct);

internal static class CliOperations
{
    internal static async Task<JsonObject> ExecuteAsync(string command, ParseResult arguments, CancellationToken ct, ExportInputReader? openExport = null,
        ExportPreparer? prepareExport = null) => command switch
    {
        "autopilot" => await CliAutopilot.RunAsync(arguments, ServicesMergeAdapter.Connector, ct, openExport, prepareExport).ConfigureAwait(false),
        "check" => await CliCheck.RunAsync(arguments, ct, openExport).ConfigureAwait(false),
        "probe" => await ProbeAsync(arguments, ct).ConfigureAwait(false),
        "encoders" => new() { ["encoders"] = Node((await new EncoderProbe().ProbeAsync(WindowsAdapterIdentity.Read(), null, ct).ConfigureAwait(false)).ToArray(), CliDataJson.Default.EncoderInfoArray) },
        "plan" => await PlanAsync(arguments, ct).ConfigureAwait(false),
        "export" => await ExportAsync(arguments, ct, openExport, prepareExport).ConfigureAwait(false),
        "transcribe" => await TranscribeAsync(arguments, ct).ConfigureAwait(false),
        "render-caption" => await CaptionRendering.RunAsync(arguments, ct).ConfigureAwait(false),
        "find-clips" => await FindClipsAsync(arguments, ct).ConfigureAwait(false),
        "llm-test" => await TestLlmAsync(arguments, ct).ConfigureAwait(false),
        "analyze-frames" => await CliAnalyzeFrames.RunAsync(arguments, CliFrameSources.Installed(), ct).ConfigureAwait(false),
        _ when command.StartsWith("models ", StringComparison.Ordinal) => await ModelsAsync(command[7..], arguments, ct).ConfigureAwait(false),
        _ => throw new CliUsageException("Specify a models subcommand.")
    };

    private static async Task<JsonObject> ProbeAsync(ParseResult arguments, CancellationToken ct)
    {
        var media = await new FfmpegMediaProbe().ProbeAsync(arguments.GetValue<string>("media")!, ct).ConfigureAwait(false);
        return Node(media, CliDataJson.Default.MediaInfo)!.AsObject();
    }

    private static async Task<JsonObject> PlanAsync(ParseResult arguments, CancellationToken ct)
    {
        var project = await ReadProjectAsync(Required(arguments, "--open"), ct).ConfigureAwait(false);
        var plan = BuildPlan(project, false);
        return new()
        {
            ["sampleRate"] = plan.SampleRate, ["totalSamples"] = plan.TotalSamples, ["outputSamples"] = plan.OutputSamples,
            ["durationSeconds"] = plan.Duration, ["cuts"] = Ranges(plan.Cuts), ["kept"] = Ranges(plan.Kept)
        };
    }

    private static JsonArray Ranges(IReadOnlyList<MediaInterval> intervals)
    {
        var result = new JsonArray();
        foreach (var interval in intervals) result.Add(new JsonArray(JsonValue.Create(interval.StartSample), JsonValue.Create(interval.EndSample)));
        return result;
    }

    private static async Task<(Project? Project, MediaInfo Media)> OpenExportInputAsync(string path, CancellationToken ct)
    {
        if (!Path.GetExtension(path).Equals(".voxclip", StringComparison.OrdinalIgnoreCase))
            return (null, await ProbeInputAsync(path, ct).ConfigureAwait(false));
        var opened = await ServicesMergeAdapter.Projects().LoadAsync(path, ct).ConfigureAwait(false);
        if (opened.ResolvedMediaPath is null)
        {
            if (opened.Project.Media.SpokenSources is { Count: > 0 })
                return (opened.Project, MediaInfo.FromReference(opened.Project.Media.Source));
            throw new VoxClipException(VoxClipErrorCode.MediaMissing, $"Can't find {Path.GetFileName(opened.Project.Media.Source.AbsolutePath)}. Edits are saved.");
        }
        return (opened.Project, await ProbeInputAsync(opened.ResolvedMediaPath, ct).ConfigureAwait(false));
    }

    private static async Task<JsonObject> ExportAsync(ParseResult arguments, CancellationToken ct, ExportInputReader? openExport, ExportPreparer? prepareExport)
    {
        var timer = Stopwatch.StartNew();
        var prepared = await PrepareExportAsync(arguments, ct, openExport).ConfigureAwait(false);
        // Said before the file is written, as the export window says it: the file has no graphics (scenes.md) and the sounds
        // the Mac makes are silent in it (editing §10.9).
        if (!arguments.GetValue<bool>("--quiet"))
            foreach (var note in VoxClip.Core.Domain.Scenes.ProjectScenes.MacOnlyNotes(prepared.Project, [(prepared.Target as ExportTarget.Clip)?.Id]))
                Console.Error.WriteLine(note);
        var result = await WriteExportAsync(prepared, arguments, ct, prepareExport).ConfigureAwait(false);
        var fields = Node(result, CliDataJson.Default.ExportResult)!.AsObject();
        fields["captionStyle"] = prepared.Style; fields["aspect"] = prepared.AspectName; fields["elapsedSeconds"] = timer.Elapsed.TotalSeconds;
        fields["music"] = CliMusic.Json(prepared.Snapshot.Clip?.Music?.Entry);
        return fields;
    }

    /// <summary>What an export run renders, prepared from its arguments: the project with the run's edits, the compose snapshot the
    /// encoder is handed (captions laid out, Voice Lab captured, the clip's controls and effects) and the destination. The export
    /// self-check (<c>check</c>, autopilot) reads the same snapshot. <paramref name="checkingOutputs"/> false skips the checks of the
    /// destination and sidecars, which a check of an existing export doesn't write.</summary>
    internal static async Task<PreparedExport> PrepareExportAsync(ParseResult arguments, CancellationToken ct, ExportInputReader? openExport, bool checkingOutputs = true)
    {
        var path = Required(arguments, "--open");
        var destination = Required(arguments, "--export");
        if (Path.GetExtension(path).Equals(".voxclip", StringComparison.OrdinalIgnoreCase) && arguments.GetValue<string?>("--transcript") is not null)
            throw new CliUsageException("--transcript only applies when --open is a media file.");
        var requestedStyle = arguments.GetValue<string?>("--style");
        var requestedCaptionStyle = requestedStyle is null or "off" ? null : CaptionRendering.LoadStyle(requestedStyle);
        if (checkingOutputs) ValidateOutputs(arguments, path, destination);
        if (!File.Exists(path)) throw new FileNotFoundException();
        destination = OutputSafety.Resolve(destination);
        var (openedProject, media) = await (openExport ?? OpenExportInputAsync)(path, ct).ConfigureAwait(false);
        var dataRoot = DataLocations.Resolve().Root;
        var musicOverride = arguments.GetValue<string?>("--music") is { } track ? CliMusic.Saved(track, openedProject, dataRoot)
            : arguments.GetValue<string?>("--music-file") is { } file ? await CliMusic.LocalAsync(file, ct).ConfigureAwait(false) : null;
        // A project's clip renders in its own caption style (its pick, else the project default; design §6.6). A --range clip is new,
        // so it follows the default.
        var exportedClip = arguments.GetValue<string?>("--range") is not null ? null : arguments.GetValue<string?>("--clip") ?? openedProject?.Edits.ActiveClipId;
        var style = requestedStyle ?? (openedProject is null ? "off" : ClipCaptionStyles.StyleId(openedProject, exportedClip));
        var captionStyle = requestedCaptionStyle ?? (style == "off" ? null : CaptionRendering.LoadStyle(style));
        RequireAudioOutput(media.Audio is not null, arguments.GetValue<string?>("--audio-out"));
        RequireSrtOutput(style, arguments.GetValue<string?>("--srt"));
        if (checkingOutputs) ValidateOutputs(arguments, media.Path, destination, path);
        Project project;
        if (openedProject is not null) project = openedProject;
        else
        {
            if (arguments.GetValue<string?>("--clip") is not null) throw new CliUsageException("The requested clip does not exist.");
            if (arguments.GetValue<string?>("--transcript") is { } transcriptPath)
            {
                var transcript = await ReadTranscriptAsync(transcriptPath, ct).ConfigureAwait(false);
                project = NewProject(media, transcript, string.Empty);
            }
            else project = media.Audio is null ? NewProject(media, null, string.Empty) : await TranscribeMediaAsync(media, arguments, ct).ConfigureAwait(false);
        }
        ValidateRequestedScope(project.Edits.Clips, ProjectClock.Build(project).Words.Count,
            arguments.GetValue<string?>("--clip"), arguments.GetValue<string?>("--range"));
        if (arguments.GetValue<bool>("--cut-fillers") || arguments.GetValue<bool>("--tighten-pauses") ||
            arguments.GetValue<string?>("--clip") is not null || arguments.GetValue<string?>("--range") is not null)
        {
            var state = ApplyExportEdits(State(project), arguments.GetValue<bool>("--cut-fillers"), arguments.GetValue<bool>("--tighten-pauses"),
                arguments.GetValue<string?>("--clip"), arguments.GetValue<string?>("--range"));
            project = EditingEngine.ApplyToProject(project, state);
        }
        var scope = project.Edits.ActiveClipId is { } clipId ? VoiceLabOutputScope.Clip(clipId) : VoiceLabOutputScope.Full;
        VoiceLabRenderInput? voice = null;
        if (project.SchemaVersion >= 3)
        {
            var prepared = VoiceLabRenderContract.Prepare(project, scope, VoiceLabLabelPosition.TopRight);
            if (prepared.OutputPlan.RequiresSyntheticRendering)
                voice = VoiceLabRenderInput.Capture(project, prepared, Path.Combine(DataLocations.Resolve().Root, "VoiceLab"));
        }
        else VoiceLabProject.RequireLegacyRendering(project, scope);
        var plan = BuildPlanUnchecked(project, true);
        if (voice is null)
            RequireExportable(plan, project.Transcript is null || EditingEngine.Summarize(State(project)).CanExport);
        else if (voice.Prepared.OutputPlan.OutputSamples <= 0)
            throw new VoxClipException(VoxClipErrorCode.EverythingCut, "Keep at least one word before exporting.");
        if (media.IsHdr && !ToneMapper.Available && !arguments.GetValue<bool>("--quiet"))
            Console.Error.WriteLine("This video is HDR. Colours are converted to standard range and may look flatter.");
        var requestedAspect = arguments.GetValue<string?>("--aspect");
        var aspect = requestedAspect is null or "4:5" ? project.Export.Aspect : Aspect(requestedAspect);
        var quality = arguments.GetValue<string?>("--quality") is { } qualityText ? qualityText == "high" ? ExportQuality.High : ExportQuality.Standard : project.Export.Quality;
        // A clip render carries its controls (speed, frame, look, levels, flip, turn) and the scope's effects (design §6.9, ai.md §18.5).
        var clip = ClipRenderInput.Resolve(project, project.Edits.ActiveClipId, dataRoot, SharedResources.ResolveRoot());
        if (requestedAspect == "4:5")
        {
            var controls = clip?.Controls ?? new ProjectClipControls("", 1, null, ClipLook.Original, 0, 0, 0, false, false, 0);
            clip = (clip ?? new(null, null)) with { Controls = controls with { Shape = ClipShape.PortraitFourFive } };
        }
        else if (requestedAspect is not null && clip?.Controls is { Shape: not null } saved)
        {
            var controls = saved with { Shape = null };
            clip = clip with { Controls = controls.IsDefault ? null : controls };
        }
        var aspectName = clip?.Controls?.Shape switch
        {
            ClipShape.Landscape => "16:9", ClipShape.Portrait => "9:16", ClipShape.Square => "1:1", ClipShape.PortraitFourFive => "4:5",
            _ => AspectText(aspect)
        };
        if (musicOverride is not null) clip = (clip ?? new(null, null)) with { Music = musicOverride };
        if (checkingOutputs && clip?.Music is { } music) ValidateOutputs(arguments, media.Path, destination, path, music.AssetPath);
        var size = ClipControlsRendering.OutputSize(media.OrientedSize, aspect, clip?.Controls);
        var fps = ExportPresets.OutputFrameRate(arguments.GetValue<string?>("--fps") is { } fpsText
            ? double.Parse(fpsText, NumberStyles.Float, CultureInfo.InvariantCulture) : media.Video?.FrameRate ?? 30);
        var output = new OutputSpec(size, fps, ClipControlsRendering.VideoBitrate(size, aspect, quality, fps, clip?.Controls));
        CaptionTrack? captions = null;
        if (captionStyle is not null)
        {
            // Bleeped words masked, then the scope's translated captions (ai.md §18.2).
            var words = CaptionTranslations.Shown(voice?.Prepared.OutputPlan.Captions ?? EditingEngine.CaptionWords(State(project), plan),
                project, project.Edits.ActiveClipId, clip?.Effects?.Effects);
            captions = await CaptionEngine.BuildAsync(new(captionStyle, ClipCaptionStyles.Settings(project, exportedClip) with { StyleId = captionStyle.Id }, size,
                words, project.Transcript?.Language,
                voice?.Prepared.OutputPlan.Duration ?? plan.Duration), ServicesMergeAdapter.GlyphShaper(), null, ct).ConfigureAwait(false);
        }
        var snapshot = new ComposeSnapshot(media, plan, style == "off" ? null : captions, output)
            { VoiceLab = voice, Clip = clip, LutDataRoot = DataLocations.Resolve().Root };
        snapshot = snapshot.VoiceLab?.CaptureSnapshot(snapshot) ?? snapshot;
        snapshot = await RecordingRendering.BindAsync(project, snapshot, new ProjectStore(), path, ct).ConfigureAwait(false);
        // Screen recordings placed over this scope replace the picture there, upright (doc/spec/context-demo.md).
        snapshot = snapshot with
        {
            ContextDemo = VoxClip.Core.Domain.ContextDemo.ContextDemoRendering.Resolve(project, project.Edits.ActiveClipId, snapshot.Timeline, DataLocations.Resolve().Root),
            Footage = await FootageRendering.ResolveAsync(project, snapshot, new ProjectStore(), path, ct).ConfigureAwait(false),
        };
        var target = project.Edits.ActiveClipId is { } selectedClip ? (ExportTarget)new ExportTarget.Clip(selectedClip) : new ExportTarget.FullEdit();
        var loudness = arguments.GetValue<string?>("--loudness") == "off" ? ExportLoudness.Off : ExportLoudness.Social;
        return new(project, snapshot, target, aspect, aspectName, quality, captions, style, destination, loudness);
    }

    /// <summary>Encodes <paramref name="prepared"/> and publishes it with the sidecars the arguments ask for.</summary>
    internal static async Task<ExportResult> WriteExportAsync(PreparedExport prepared, ParseResult arguments, CancellationToken ct, ExportPreparer? prepareExport)
    {
        var (snapshot, target, aspect, quality, captions, destination) = (prepared.Snapshot, prepared.Target, prepared.Aspect, prepared.Quality, prepared.Captions, prepared.Destination);
        var audioPath = arguments.GetValue<string?>("--audio-out") is { } audioDestination ? OutputSafety.Resolve(audioDestination) : null;
        var includeMusic = arguments.GetValue<bool>("--with-music") && snapshot.Clip?.Music is not null;
        var srtPath = arguments.GetValue<string?>("--srt") is { } srtDestination ? OutputSafety.Resolve(srtDestination) : null;
        var destinations = ExportDestinations(snapshot, destination, srtPath, audioPath);
        // The exporter prepares the sidecar partial; the CLI owns publication of the complete set.
        Exporter.Validate(new(snapshot, target, aspect, quality, destination, null));
        var projectPath = Required(arguments, "--open");
        var recordings = prepared.Project.Media.SpokenSources is { Count: > 0 }
            ? await RecordingRendering.AvailableAsync(prepared.Project, new ProjectStore(), projectPath, ct).ConfigureAwait(false) : null;
        ValidateExportDestinations(snapshot, destinations, recordings?.Values.Select(source => source.AbsolutePath));
        if (snapshot.VoiceLab is { Prepared.OutputPlan.RequiresSyntheticRendering: true })
        {
            var peak = Exporter.VoiceLabOutputAllocations(new(snapshot, target, aspect, quality,
                destination, srtPath), true).ToList();
            if (audioPath is not null)
            {
                var dataBytes = VoiceLabCapacity.Bytes(includeMusic ? snapshot.RenderedSamples : snapshot.Timeline.OutputSamples, 8);
                if (dataBytes > uint.MaxValue - 36L)
                    throw new VoxClipException(VoxClipErrorCode.ExportFailed,
                        "The edited WAV is too long for the supported WAV format. Your edits are saved.");
                peak.Add(new(audioPath, VoiceLabCapacity.Bytes(dataBytes, 1, 44)));
                peak.Add(VoiceLabCapacity.Rollback(audioPath));
            }
            VoiceLabCapacity.Require(snapshot, peak.ToArray());
        }
        var ownedPartials = new HashSet<string>(StringComparer.Ordinal);
        ExportResult result;
        try
        {
            if (audioPath is not null)
            {
                await EditedAudioReader.WriteWaveAsync(snapshot, audioPath, ct, false, includeMusic).ConfigureAwait(false);
                ownedPartials.Add(audioPath);
            }
            if (srtPath is not null)
            {
                using var stream = OutputSafety.CreatePartial(srtPath + ".partial");
                ownedPartials.Add(srtPath);
                await using var writer = new StreamWriter(stream, new UTF8Encoding(false));
                await writer.WriteAsync(Exporter.Subtitles(captions, snapshot.Speed.Speed).AsMemory(), ct).ConfigureAwait(false);
            }
            var prepare = prepareExport ?? new Exporter().PrepareAsync;
            result = await prepare(new(snapshot, target, aspect, quality, destination, null) { Loudness = prepared.Loudness },
                Progress<ExportProgress>(arguments, value => (value.Phase, value.Fraction)), ct).ConfigureAwait(false);
            ownedPartials.Add(destination);
            // The edited WAV carries the export's loudness gain and limiter (ADR-R47); the limiter ran when it reduced anything.
            if (audioPath is not null && result.Loudness is { } applied)
                WaveLoudness.Apply(audioPath + ".partial", new(applied.GainDb, SocialLoudnessLimit.None, applied.LimiterMaxReductionDb > 0), ct);
            if (snapshot.VoiceLab is { Prepared.OutputPlan.RequiresSyntheticRendering: true })
                ownedPartials.Add(destination + ".provenance.json");
            ct.ThrowIfCancellationRequested();
            OutputSafety.Publish(destinations, ct: ct);
            result = result with { Srt = srtPath };
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { throw ExportErrors.Map(error, destination); }
        finally { foreach (var outputPath in ownedPartials) OutputSafety.DeletePartial(outputPath + ".partial"); }
        return result;
    }

    internal static string[] ExportDestinations(ComposeSnapshot snapshot, string destination, string? srtPath, string? audioPath)
    {
        var paths = new List<string> { destination };
        if (srtPath is not null) paths.Add(srtPath);
        if (audioPath is not null) paths.Add(audioPath);
        if (snapshot.VoiceLab is { Prepared.OutputPlan.RequiresSyntheticRendering: true })
            paths.Add(destination + ".provenance.json");
        return paths.ToArray();
    }

    internal static void ValidateExportDestinations(ComposeSnapshot snapshot, IReadOnlyList<string> destinations, IEnumerable<string>? recordings = null)
    {
        var protectedPaths = new List<string> { snapshot.Media.Path };
        protectedPaths.AddRange(snapshot.SpanSources.Select(source => source.Path));
        if (recordings is not null) protectedPaths.AddRange(recordings);
        if (snapshot.Clip?.Music is { } music) protectedPaths.Add(music.AssetPath);
        if (snapshot.VoiceLab is { } input)
        {
            var project = input.IsolatedProject();
            protectedPaths.AddRange(project.VoiceLab.Assets?.Select(asset =>
                Path.Combine(input.PaidRoot, project.Id, Path.GetFileName(asset.File))) ?? []);
        }
        OutputSafety.Validate(protectedPaths, destinations);
    }

    private static void ValidateOutputs(ParseResult arguments, string source, string destination, string? project = null, string? music = null)
    {
        var outputs = new[] { destination, arguments.GetValue<string?>("--audio-out"), arguments.GetValue<string?>("--srt") }.OfType<string>();
        var inputs = new[] { source, project, music, arguments.GetValue<string?>("--transcript"), arguments.GetValue<string?>("--music-file") }.OfType<string>();
        try { OutputSafety.Validate(inputs, outputs); }
        catch (VoxClipException exception) { throw new CliUsageException(exception.Message); }
    }

    internal static void RequireExportable(EditPlan plan, bool canExport)
    {
        if (plan.OutputSamples <= 0 || !canExport)
            throw new VoxClipException(VoxClipErrorCode.EverythingCut, "Keep at least one word before exporting.");
    }

    internal static (int Start, int End) ParseRange(string range, int wordCount)
    {
        var bounds = range.Split(':');
        if (bounds.Length != 2 || !int.TryParse(bounds[0], NumberStyles.None, CultureInfo.InvariantCulture, out var first) ||
            !int.TryParse(bounds[1], NumberStyles.None, CultureInfo.InvariantCulture, out var last) || first > last || last >= wordCount)
            throw new CliUsageException("--range must be non-negative inclusive start:end indices inside the transcript, with start <= end.");
        return (first, last);
    }

    internal static void RequireAudioOutput(bool hasAudio, string? output)
    {
        if (!hasAudio && output is not null) throw new CliUsageException("This video has no audio track, so --audio-out has nothing to write.");
    }

    internal static void RequireSrtOutput(string style, string? output)
    {
        if (style == "off" && output is not null) throw new CliUsageException("Captions are off, so --srt has nothing to write. Choose a caption style with --style.");
    }

    internal static void ValidateRequestedScope(IReadOnlyList<ClipRange> clips, int wordCount, string? clip, string? range)
    {
        if (clip is not null && !clips.Any(item => item.Id == clip)) throw new CliUsageException("The requested clip does not exist.");
        if (range is not null) ParseRange(range, wordCount);
    }

    internal static EditState ApplyExportEdits(EditState state, bool cutFillers, bool tightenPauses, string? clip, string? range,
        Func<EditState, EditOperation, EditState>? reduce = null)
    {
        ValidateRequestedScope(state.Clips, state.Transcript.Words.Count, clip, range);
        reduce ??= EditingEngine.Reduce;
        if (clip is not null) state = reduce(state, new EditOperation.SetActiveClip(clip));
        if (range is not null)
        {
            var bounds = ParseRange(range, state.Transcript.Words.Count);
            var start = state.Transcript.Words[bounds.Start].Id;
            var end = state.Transcript.Words[bounds.End].Id;
            if (state.ProjectClock?.ContainsRange(start, end) == false)
                throw new CliUsageException("A word range must come from one recording.");
            var id = "cli-range";
            for (var suffix = 2; state.Clips.Any(item => item.Id == id); suffix++) id = "cli-range-" + suffix.ToString(CultureInfo.InvariantCulture);
            var selected = new ClipRange(id, start, end, null, ClipOrigin.Manual, null, null, true);
            state = reduce(state, new EditOperation.AddClip(selected));
            state = reduce(state, new EditOperation.SetActiveClip(selected.Id));
        }
        if (cutFillers) state = reduce(state, new EditOperation.CutFillers());
        if (tightenPauses) state = reduce(state, new EditOperation.TightenPauses());
        return state;
    }

    private static async Task<JsonObject> TranscribeAsync(ParseResult arguments, CancellationToken ct)
    {
        var source = Required(arguments, "--open");
        var output = Required(arguments, "--out");
        try { OutputSafety.Validate([source], new[] { output, arguments.GetValue<string?>("--raw-out") }.OfType<string>()); }
        catch (VoxClipException exception) { throw new CliUsageException(exception.Message); }
        var media = await ProbeInputAsync(source, ct).ConfigureAwait(false);
        var project = await TranscribeMediaAsync(media, arguments, ct).ConfigureAwait(false);
        await ServicesMergeAdapter.Projects().SaveAsync(project, output, ct).ConfigureAwait(false);
        RecordingTranscriptCache.Write(project.Media.Source.ContentKey, DataLocations.Resolve().Cache, project.Transcript!);
        if (arguments.GetValue<string?>("--raw-out") is { } rawPath)
        {
            var cache = Path.Combine(DataLocations.Resolve().Cache, project.Media.Source.ContentKey, "transcripts");
            var rawKey = project.Transcript!.RawKey;
            if (rawKey.Length != 64 || rawKey.Any(character => !char.IsAsciiHexDigit(character)))
                throw new VoxClipException(VoxClipErrorCode.TranscriptionFailed, "The transcription service returned an invalid raw cache key. Your video is still here.");
            var sources = Directory.Exists(cache) ? Directory.GetFiles(cache, "*-" + rawKey[..8] + ".json") : [];
            if (sources.Length != 1) throw new VoxClipException(VoxClipErrorCode.TranscriptionFailed, "The transcription service did not return one matching raw cache entry. Your video is still here.");
            await AtomicWriteAsync(rawPath, await File.ReadAllTextAsync(sources[0], ct).ConfigureAwait(false), ct).ConfigureAwait(false);
        }
        return new() { ["output"] = Path.GetFullPath(output), ["words"] = project.Transcript!.Words.Count };
    }

    private static Task<Project> TranscribeMediaAsync(MediaInfo media, ParseResult arguments, CancellationToken ct) =>
        TranscribeMediaAsync(media, arguments, arguments.GetValue<string?>("--model"), arguments.GetValue<bool>("--diarize"), !arguments.GetValue<bool>("--no-dtw"), null, ct);

    /// <summary>Extracts the speech audio and transcribes it into a new project. <paramref name="model"/> is the transcription model (the
    /// <c>autopilot</c> command names it <c>--transcription-model</c>); <paramref name="clock"/> times the audio and transcribe stages.</summary>
    internal static async Task<Project> TranscribeMediaAsync(MediaInfo media, ParseResult arguments, string? model, bool diarize, bool dtw,
        Core.Domain.Autopilot.ClaudeModeClock? clock, CancellationToken ct)
    {
        var engineText = arguments.GetValue<string?>("--engine") ?? "whisper";
        if (engineText == "apple") throw new VoxClipException(VoxClipErrorCode.SpeechAssetsUnavailable, "Apple Speech is available only in the native macOS CLI.");
        if (media.Audio is null) throw new VoxClipException(VoxClipErrorCode.NoAudioTrack, "This video has no audio track, so there is nothing to transcribe.");
        var engine = engineText == "elevenlabs" ? TranscriptEngine.Elevenlabs : TranscriptEngine.Whispercpp;
        var language = arguments.GetValue<string?>("--language") ?? "auto";
        if (engine == TranscriptEngine.Elevenlabs)
        {
            if (string.IsNullOrWhiteSpace(await new EnvironmentKeyProvider().GetKeyAsync("elevenlabs-api-key", ct).ConfigureAwait(false)))
                throw new VoxClipException(VoxClipErrorCode.KeyMissing, "Set VOXCLIP_ELEVENLABS_API_KEY to use ElevenLabs.");
        }
        else
        {
            var installed = await ServicesMergeAdapter.ModelStorage().ListInstalledAsync(ct).ConfigureAwait(false);
            if (model is null)
            {
                if (installed.Count == 0) throw new VoxClipException(VoxClipErrorCode.ModelMissing, "Install a Whisper model with voxclip-cli models install before transcribing.");
                var catalog = await ServicesMergeAdapter.Models().GetModelsAsync(ct).ConfigureAwait(false);
                model = catalog.FirstOrDefault(item => item.Engine == engine && installed.Any(local => local.Id == item.Id && local.Verified) &&
                    (language == "auto" || item.Languages.Contains(language) || item.Languages.Contains("*")))?.Id;
            }
            if (model is null || !installed.Any(item => item.Id == model && item.Verified))
                throw new VoxClipException(VoxClipErrorCode.ModelMissing, "The selected Whisper model is not installed and verified.");
        }
        var audioStart = clock?.Elapsed ?? 0;
        var key = await ServicesMergeAdapter.Projects().ComputeContentKeyAsync(media.Path, null, ct).ConfigureAwait(false);
        var extracted = await new CacheIndex(DataLocations.Resolve().Cache).ExtractAudioAsync(new FfmpegAudioExtractor(), media, key,
            Progress<MediaProgress>(arguments, value => (value.Phase, value.Fraction)), ct).ConfigureAwait(false);
        clock?.Record(Core.Domain.Autopilot.ClaudeModeStage.Audio, null, audioStart);
        var plan = new TranscriptionPlan(engine, model, language == "auto" ? new LanguageChoice.Auto() : new LanguageChoice.Forced(language),
            new(diarize, Dtw: dtw));
        var transcribeStart = clock?.Elapsed ?? 0;
        var transcript = await ServicesMergeAdapter.TranscribeAsync(new(plan, extracted.Audio, key), extracted.Envelope,
            Progress<TranscriptionProgress>(arguments, value => (value.Stage.ToString(), value.Fraction)), ct).ConfigureAwait(false);
        clock?.Record(Core.Domain.Autopilot.ClaudeModeStage.Transcribe, null, transcribeStart);
        return NewProject(media, transcript, key);
    }

    internal static async Task<MediaInfo> ProbeInputAsync(string path, CancellationToken ct)
    {
        try { return await new FfmpegMediaProbe().ProbeAsync(path, ct).ConfigureAwait(false); }
        catch (VoxClipException exception) when (exception.Code == VoxClipErrorCode.DecodeFailed) { throw new CliInputException(exception); }
    }

    private static async Task<JsonObject> ModelsAsync(string operation, ParseResult arguments, CancellationToken ct)
    {
        var catalog = ServicesMergeAdapter.Models(); var store = ServicesMergeAdapter.ModelStorage();
        var id = operation == "list" ? null : arguments.GetValue<string>("id");
        switch (operation)
        {
            case "list":
                return new() { ["models"] = Node((await catalog.GetModelsAsync(ct).ConfigureAwait(false)).ToArray(), CliDataJson.Default.TranscriptionModelArray),
                    ["installed"] = Node((await store.ListInstalledAsync(ct).ConfigureAwait(false)).ToArray(), CliDataJson.Default.InstalledModelArray) };
            case "install": return new() { ["model"] = Node(await ServicesMergeAdapter.ModelInstaller(arguments.GetValue<bool>("--quiet") ? null : Console.Error).InstallAsync(id!, Progress<ModelDownloadProgress>(arguments,
                value => (value.Stage, value.TotalBytes is > 0 ? value.BytesReceived / (double)value.TotalBytes : null)), ct).ConfigureAwait(false), CliDataJson.Default.InstalledModel) };
            case "verify":
                if (!await store.VerifyAsync(id!, null, ct).ConfigureAwait(false)) throw new VoxClipException(VoxClipErrorCode.ModelChecksumMismatch, "The model did not match its checksum. Install it again.");
                return new() { ["id"] = id, ["verified"] = true };
            case "remove": await store.RemoveAsync(id!, ct).ConfigureAwait(false); return new() { ["id"] = id, ["removed"] = true };
            default: throw new CliUsageException("Unknown models subcommand.");
        }
    }

    private static async Task<JsonObject> FindClipsAsync(ParseResult arguments, CancellationToken ct)
    {
        var project = await ReadProjectAsync(Required(arguments, "--open"), ct).ConfigureAwait(false);
        if (project.Transcript is null) throw new VoxClipException(VoxClipErrorCode.NoSpeech, "This project has no transcript.");
        var connector = Connector(Required(arguments, "--connector"));
        var model = arguments.GetValue<string?>("--model") ?? await DefaultModelAsync(connector, ct).ConfigureAwait(false);
        var preset = Enum.Parse<ClipPreset>(Required(arguments, "--preset"), true);
        var clock = preset == ClipPreset.BestTakes ? ProjectClock.Build(project) : null;
        var finder = await AiMergeAdapter.CreateClipFinderAsync(ct).ConfigureAwait(false);
        var dryRun = arguments.GetValue<bool>("--dry-run");
        var result = await finder.FindClipsAsync(new(clock?.Words ?? project.Transcript.Words, project.Edits.Corrections,
            project.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal), preset, arguments.GetValue<string?>("--instruction"), project.Transcript.Language,
            connector, model, !arguments.GetValue<bool>("--no-snap"), dryRun, clock is null ? null : RecordingProposalContext.Create(clock))
            { Notes = new RecordingNotes.RequestContext(project) },
            Progress<ClipFinderProgress>(arguments, value => (value.Stage, value.Fraction)), ct).ConfigureAwait(false);
        if (dryRun)
        {
            var prompts = finder.DryRunRequests.Select(request => (JsonNode)new JsonObject
            {
                ["system"] = request.System, ["cachedBlock"] = request.CachedBlock ?? "", ["instruction"] = request.Instruction
            }).ToArray();
            var output = new JsonObject { ["prompts"] = new JsonArray(prompts) };
            if (result.SkillNotices.Count > 0)
            {
                var notices = new JsonObject();
                foreach (var (name, text) in result.SkillNotices.OrderBy(pair => pair.Key, StringComparer.Ordinal))
                    notices[name] = text;
                output["skillNotices"] = notices;
            }
            return output;
        }
        return AiMergeAdapter.ClipResult(result);
    }

    private static async Task<JsonObject> TestLlmAsync(ParseResult arguments, CancellationToken ct)
    {
        var connectorId = Connector(Required(arguments, "--connector"));
        var connector = ServicesMergeAdapter.Connector(connectorId);
        var model = arguments.GetValue<string?>("--model") ?? await DefaultModelAsync(connectorId, ct).ConfigureAwait(false);
        var catalog = JsonNode.Parse(await File.ReadAllTextAsync(Path.Combine(SharedResources.ResolveRoot(), "catalog", "llm-providers.json"), ct).ConfigureAwait(false))!;
        var test = catalog["testRequest"] ?? throw new VoxClipException(VoxClipErrorCode.SharedResourcesMissing, "The LLM test request is missing from the catalogue.");
        var request = new LlmRequest(LlmFeature.Test, test["system"]!.GetValue<string>(), null,
            test["instruction"]!.GetValue<string>(), "voxclip_test", test["schema"]!.DeepClone().AsObject(), 2048, Effort.Low, TimeSpan.FromSeconds(120), null, "cli-test");
        var keyProvider = new EnvironmentKeyProvider();
        var runner = ServicesMergeAdapter.Runner(keyProvider, await AiMergeAdapter.CreateRedactorAsync(keyProvider, ct).ConfigureAwait(false));
        var timer = Stopwatch.StartNew();
        var result = await runner.RunAsync(request, connector, model, ct).ConfigureAwait(false);
        if (result.Object["ok"]?.GetValue<bool>() != true || result.Object["echo"]?.GetValue<string>().Trim().ToLowerInvariant() != "voxclip")
            throw new VoxClipException(VoxClipErrorCode.ProviderError, "The model answered, but not as expected.");
        return new() { ["model"] = result.Model, ["elapsedSeconds"] = timer.Elapsed.TotalSeconds, ["usedFallback"] = result.UsedFallback };
    }

    internal static async Task<string> DefaultModelAsync(ConnectorId connector, CancellationToken ct) =>
        (await ServicesMergeAdapter.LlmModels().GetModelsAsync(connector, ct).ConfigureAwait(false)).FirstOrDefault()?.Id ??
        throw new VoxClipException(VoxClipErrorCode.ModelMissing, "Select a model with --model.");

    internal static ConnectorId Connector(string name) => name switch
    {
        "anthropic" => ConnectorId.Anthropic, "openai" => ConnectorId.OpenAI, "xai" => ConnectorId.Xai, "gemini" => ConnectorId.Gemini,
        "ollama" => ConnectorId.Ollama, "lmstudio" => ConnectorId.LmStudio, "claude-code" => ConnectorId.ClaudeCode, "codex" => ConnectorId.Codex,
        _ => throw new CliUsageException("Unknown connector id or connector unsupported on Windows.")
    };

    internal static async Task<Project> ReadProjectAsync(string path, CancellationToken ct)
    {
        try { return ProjectSerialization.Deserialize(await File.ReadAllTextAsync(path, ct).ConfigureAwait(false)); }
        catch (IOException exception) { throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "This project file can't be read: the file could not be opened.", exception); }
    }

    internal static async Task<TranscriptModel> ReadTranscriptAsync(string path, CancellationToken ct)
    {
        try
        {
            var transcript = JsonSerializer.Deserialize(await File.ReadAllTextAsync(path, ct).ConfigureAwait(false), CliDataJson.Default.Transcript) ?? throw new JsonException();
            if (transcript.Words is null || transcript.Engine is null || transcript.SchemaVersion != 1) throw new JsonException();
            var ids = new HashSet<string>(StringComparer.Ordinal); var previous = double.NegativeInfinity;
            foreach (var word in transcript.Words)
            {
                if (string.IsNullOrWhiteSpace(word.Id) || word.Text is null || !ids.Add(word.Id) || !double.IsFinite(word.Start) || !double.IsFinite(word.End) || word.Start < 0 || word.Start < previous || word.End <= word.Start || word.Timing == TimingSource.Estimated) throw new JsonException();
                previous = word.Start;
            }
            return transcript;
        }
        catch (Exception exception) when (exception is IOException or JsonException)
        { throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "This project file can't be read: the stored transcript is invalid.", exception); }
    }

    internal static EditPlan BuildPlan(Project project, bool activeClip)
    {
        VoiceLabProject.RequireLegacyRendering(project, activeClip && project.Edits.ActiveClipId is { } id ? VoiceLabOutputScope.Clip(id) : VoiceLabOutputScope.Full);
        return BuildPlanUnchecked(project, activeClip);
    }

    private static EditPlan BuildPlanUnchecked(Project project, bool activeClip)
    {
        var reference = project.Media.Source;
        var rate = reference.Audio?.SampleRate ?? 48_000;
        if (project.Media.SpokenSources is not { Count: > 0 } && project.Edits.CutWordIds.Count == 0 && project.Edits.CutPauseIds.Count == 0 && (!activeClip || project.Edits.ActiveClipId is null))
        {
            var total = checked((long)Math.Floor(reference.DurationSeconds * rate + 0.5));
            return new(rate, total, [], total > 0 ? [new(0, total)] : [], total, []);
        }
        var state = State(project);
        if (!activeClip) state = state with { ActiveClipId = null };
        return EditingEngine.BuildPlan(state, reference.DurationSeconds, rate);
    }

    private static EditState State(Project project)
        => EditingEngine.FromProject(project) ?? throw new VoxClipException(VoxClipErrorCode.NoSpeech, "This project has no transcript to edit.");

    internal static Project NewProject(MediaInfo media, TranscriptModel? transcript, string key)
    {
        var now = DateTimeOffset.UtcNow;
        // The schema's id is a dashed lowercase UUID and its writer is "VoxClip" (shared/schemas/project.schema.json), as the Mac CLI
        // writes them; a dashless id failed the v3/v4 upgrades and "voxclip-cli" failed validation on save.
        var project = new Project("voxclip-project", 1, Guid.NewGuid().ToString("D"), now, now, new("VoxClip", CliApplication.Version, OperatingSystem.IsWindows() ? "windows" : "macos"),
            new(new(media.Path, null, new FileInfo(media.Path).Length, media.DurationSeconds, key, media.Video, media.Audio)), null,
            new(1.0, 0.15, [], [], new Dictionary<string, string>(StringComparer.Ordinal), [], null),
            new("off", JsonDocument.Parse("{}").RootElement.Clone(), null, new Dictionary<string, CaptionPosition>()),
            new(ExportAspect.Source, ExportQuality.Standard, false, null), new(new Dictionary<string, string>()), new([]), new([]));
        return transcript is null ? project : ProjectStore.ReplaceTranscript(project, transcript);
    }

    internal static async Task AtomicWriteAsync(string path, string text, CancellationToken ct)
    {
        path = OutputSafety.Resolve(path);
        var temporary = path + ".partial";
        var owned = false;
        try
        {
            await using (var stream = OutputSafety.CreatePartial(temporary))
            {
                owned = true;
                await using var writer = new StreamWriter(stream, new UTF8Encoding(false));
                await writer.WriteAsync(text.AsMemory(), ct).ConfigureAwait(false);
            }
            ct.ThrowIfCancellationRequested(); OutputSafety.Publish([path], ct: ct);
        }
        finally { if (owned) OutputSafety.DeletePartial(temporary); }
    }

    internal static ExportAspect Aspect(string value) => value switch
    { "source" => ExportAspect.Source, "16:9" => ExportAspect.Landscape, "9:16" => ExportAspect.Portrait, "1:1" => ExportAspect.Square, _ => throw new CliUsageException("Invalid aspect.") };
    internal static string AspectText(ExportAspect value) => value switch
    { ExportAspect.Portrait => "9:16", ExportAspect.Landscape => "16:9", ExportAspect.Square => "1:1", _ => "source" };
    internal static string Required(ParseResult arguments, string option) => arguments.GetValue<string?>(option) ?? throw new CliUsageException("Missing " + option + ".");
    private static JsonNode? Node<T>(T value, JsonTypeInfo<T> metadata) => JsonSerializer.SerializeToNode(value, metadata);

    internal static IProgress<T> Progress<T>(ParseResult arguments, Func<T, (string Phase, double? Fraction)> describe)
        => new CliProgress<T>(arguments.GetValue<bool>("--quiet"), describe);

    private sealed class CliProgress<T>(bool quiet, Func<T, (string Phase, double? Fraction)> describe) : IProgress<T>
    {
        private string? previous;
        private readonly Stopwatch timer = Stopwatch.StartNew();
        private double lastPercentage = -1;
        public void Report(T value)
        {
            if (quiet) return;
            var (phase, fraction) = describe(value);
            var now = timer.Elapsed.TotalSeconds;
            var changed = phase != previous;
            var suffix = string.Empty;
            if (fraction is { } number && now - lastPercentage >= 1)
            { suffix = string.Create(CultureInfo.InvariantCulture, $" {number:P0}"); lastPercentage = now; }
            if (!changed && suffix.Length == 0) return;
            previous = phase;
            Console.Error.WriteLine(phase + suffix);
        }
    }
}

/// <summary>One export run as prepared (<see cref="CliOperations.PrepareExportAsync"/>): the project with the run's edits, the snapshot
/// the encoder is handed, and the run's choices.</summary>
internal sealed record PreparedExport(Project Project, ComposeSnapshot Snapshot, ExportTarget Target, ExportAspect Aspect, string AspectName, ExportQuality Quality,
    CaptionTrack? Captions, string Style, string Destination, ExportLoudness Loudness)
{
    /// <summary>The project's edit state, null without a transcript.</summary>
    internal EditState? State => EditingEngine.FromProject(Project);
}

internal sealed class CliUsageException(string message) : Exception(message);
internal sealed class CliInputException(VoxClipException failure) : Exception(failure.Message, failure)
{
    internal VoxClipException Failure { get; } = failure;
}
[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, UseStringEnumConverter = true,
    RespectRequiredConstructorParameters = true, RespectNullableAnnotations = true, UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
    Converters = new[] { typeof(UtcTimestampConverter) })]
[JsonSerializable(typeof(MediaInfo))]
[JsonSerializable(typeof(EncoderInfo[]))]
[JsonSerializable(typeof(ExportResult))]
[JsonSerializable(typeof(TranscriptModel))]
[JsonSerializable(typeof(TranscriptionModel[]))]
[JsonSerializable(typeof(InstalledModel[]))]
[JsonSerializable(typeof(InstalledModel))]
[JsonSerializable(typeof(CaptionWord[]))]
internal partial class CliDataJson : JsonSerializerContext;
