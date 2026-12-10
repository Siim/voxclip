using System.CommandLine;
using System.Globalization;
using System.Text.Json.Nodes;
using System.Threading.Channels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Frames;

namespace VoxClip.Cli;

/// <summary><c>voxclip-cli autopilot</c>: ✦ Claude does it all, headless (design §6.7, ai.md §16.12), twin of the Mac command. Probe,
/// transcription, Find Clips, then the top clips planned at once (at most three in flight; Claude Code and Codex get two more lanes) and
/// each applied as soon as its plan is ready, except colour. With <c>--out-dir</c>, exports use the assembled series look. Paid steps
/// never run here: rewrites in the creator's
/// voice and music without a matching saved track are listed as pending. Where this PC has the face models, the whole video's frame pass runs beside Find Clips and each
/// clip carries the Mac's <c>frames</c> and <c>picture</c> (<see cref="CliAutopilotFrames"/>); without them plans go as text and no clip
/// carries either.</summary>
internal static class CliAutopilot
{
    /// <summary>The command's result fields. <paramref name="connector"/> builds a connector from its id and the environment's keys.</summary>
    internal static async Task<JsonObject> RunAsync(ParseResult arguments, Func<ConnectorId, IKeyProvider, ILlmConnector> connector, CancellationToken ct,
        ExportInputReader? openExport = null, ExportPreparer? prepareExport = null, CliFrameSources? frameSources = null, string? dataRoot = null)
    {
        var clock = new ClaudeModeClock();
        var input = Path.GetFullPath(CliOperations.Required(arguments, "--open"));
        var count = arguments.GetValue<string?>("--count") is { } text ? int.Parse(text, NumberStyles.None, CultureInfo.InvariantCulture) : 3;
        var aspect = arguments.GetValue<string?>("--aspect") ?? "9:16";
        var preset = Enum.Parse<ClipPreset>(arguments.GetValue<string?>("--preset") ?? "best", true);
        var quiet = arguments.GetValue<bool>("--quiet");
        var outDir = arguments.GetValue<string?>("--out-dir") is { } folder ? Path.GetFullPath(folder) : null;
        if (outDir is not null && !Directory.Exists(outDir)) throw new CliUsageException("--out-dir must be an existing folder");
        var id = CliOperations.Connector(CliOperations.Required(arguments, "--connector"));
        void Line(string line) { if (!quiet) Console.Error.WriteLine(line); }

        // The video and its words.
        Project project;
        string? source = null;
        if (Path.GetExtension(input).Equals(".voxclip", StringComparison.OrdinalIgnoreCase))
        {
            if (arguments.GetValue<string?>("--transcript") is not null) throw new CliUsageException("--transcript only applies when --open is a media file.");
            var opened = await ServicesMergeAdapter.Projects().LoadAsync(input, ct).ConfigureAwait(false);
            project = opened.Project;
            source = opened.ResolvedMediaPath;
            if (project.Transcript is null || outDir is not null)
            {
                if (source is null) throw new VoxClipException(VoxClipErrorCode.MediaMissing, $"Can't find {Path.GetFileName(project.Media.Source.AbsolutePath)}. Edits are saved.");
                if (project.Transcript is null)
                {
                    var media = await clock.TimedAsync(ClaudeModeStage.Probe, null, () => CliOperations.ProbeInputAsync(source, ct)).ConfigureAwait(false);
                    var transcribed = await Transcribe(media, arguments, clock, ct).ConfigureAwait(false);
                    project = project with { Transcript = transcribed.Transcript };
                }
            }
        }
        else
        {
            source = input;
            var media = await clock.TimedAsync(ClaudeModeStage.Probe, null, () => CliOperations.ProbeInputAsync(input, ct)).ConfigureAwait(false);
            project = arguments.GetValue<string?>("--transcript") is { } words
                ? CliOperations.NewProject(media, await CliOperations.ReadTranscriptAsync(words, ct).ConfigureAwait(false), string.Empty)
                : await Transcribe(media, arguments, clock, ct).ConfigureAwait(false);
        }
        if (project.Transcript is not { } transcript || !transcript.Words.Any(word => word.Kind == WordKind.Word))
            throw new VoxClipException(VoxClipErrorCode.NoSpeech, "This video has no speech to make clips from.");

        // The connectors: the chosen one, and two more lanes for a CLI, which runs one process per connector.
        var root = SharedResources.ResolveRoot();
        var keys = new EnvironmentKeyProvider();
        var redactor = await AiMergeAdapter.CreateRedactorAsync(keys, ct).ConfigureAwait(false);
        ILlmConnector Make(ConnectorId wanted) => connector(wanted, keys);
        var model = arguments.GetValue<string?>("--model") ?? await CliOperations.DefaultModelAsync(id, ct).ConfigureAwait(false);
        var main = Make(id);
        IReadOnlyList<ILlmConnector> lanes = id is ConnectorId.ClaudeCode or ConnectorId.Codex ? [Make(id), Make(id)] : [];
        var catalog = ServicesMergeAdapter.LlmModels();
        var runner = ServicesMergeAdapter.Runner(keys, redactor);
        // The whole video's frames, beside Find Clips (ADR-R48 part 2): only with the face models. Images go to a CLI or a local AI that
        // takes them; an API key gets the text summary, as on the Mac.
        var frames = CliAutopilotFrames.Pass(project, source, frameSources ?? CliFrameSources.Installed(), Line);
        frames?.Start(clock);
        // The pass and every opening scan stop however the command ends.
        using var passStop = new PassStop(frames);
        var images = id is ConnectorId.ClaudeCode or ConnectorId.Codex or ConnectorId.Ollama or ConnectorId.LmStudio && main.SupportsImages;

        string? note = null;
        if (preset != ClipPreset.Best)
        {
            var prompts = JsonNode.Parse(File.ReadAllText(Path.Combine(root, "prompts", "clip-finder.json")))!;
            var presetId = preset.ToString().ToLowerInvariant();
            note = prompts["autopilotNotes"]?[presetId]?.GetValue<string>()
                ?? prompts["presets"]!.AsArray().Single(item => item!["id"]!.GetValue<string>() == presetId)!["instruction"]!.GetValue<string>();
        }
        Line("Finding clips…");
        var request = new ClipAutopilotRequest(transcript, project.Edits, new ClipAutopilotMode.Series(null))
            { Note = note, Notes = new RecordingNotes.RequestContext(project) };
        var service = new ClipAutopilotService(runner, catalog, root);
        var (moments, foundModel) = await clock.TimedAsync(ClaudeModeStage.Find, null, async () =>
        {
            try
            {
                var (selection, _) = await service.PickMomentsAsync(request, main, model, ct).ConfigureAwait(false);
                return (selection.Series.Moments, selection.Model);
            }
            catch (ClipAutopilotRequestBuilder.StorySelectionTooLongException)
            {
                Line("Long take: finding clips in parts");
                var finder = new ClipFinder(runner, wanted => wanted == id ? main : Make(wanted), root);
                return await FindInWindowsAsync(request, finder, id, model, ct).ConfigureAwait(false);
            }
        }).ConfigureAwait(false);
        var foundCount = moments.Count;
        var ranked = moments.OrderByDescending(moment => moment.Score).Take(count).ToArray();
        var fields = new JsonObject { ["clips"] = new JsonArray(), ["found"] = foundCount, ["model"] = foundModel };
        // Each exported clip is checked (ADR-R49) beside the next clips' work; --no-check skips it.
        var checks = outDir is not null && !arguments.GetValue<bool>("--no-check") ? new ClipChecks(transcript, clock, ct) : null;
        if (ranked.Length > 0)
        {
            Line($"Found {foundCount} clips. Planning the top {ranked.Length}…");
            var exports = new ClipExportRoute(openExport, prepareExport, checks);
            var (clips, plannedModel, applied) = await PlanAndApplyAsync(project, request with { Moments = ranked }, main, lanes, model, catalog, runner, root, clock, Line,
                async (made, clipId, rank) => outDir is null ? [] : await ExportClipAsync(made, clipId, rank, outDir, aspect, quiet, clock, exports, ct).ConfigureAwait(false), ct,
                frames, images, [CliAutopilotFrames.Shape(aspect)], dataRoot ?? DataLocations.Resolve().Root).ConfigureAwait(false);
            // Each exported clip's self-check, which ran beside the other clips' work.
            if (checks is not null)
                foreach (var clip in clips.OfType<JsonObject>())
                    if (clip["error"] is null && await checks.ResultAsync(clip["rank"]!.GetValue<int>()).ConfigureAwait(false) is { } check) clip["check"] = check;
            fields["clips"] = clips;
            fields["model"] = plannedModel;
            project = applied;
        }
        if (outDir is not null)
        {
            var saved = Path.Combine(outDir, "autopilot.voxclip");
            await ServicesMergeAdapter.Projects().SaveAsync(project, saved, ct).ConfigureAwait(false);
            fields["project"] = saved;
        }
        if (arguments.GetValue<bool>("--timings")) fields["timings"] = clock.Json();
        return fields;
    }

    /// <summary>Stops a frame pass when disposed.</summary>
    private sealed class PassStop(Media.Frames.VideoFramePass? pass) : IDisposable
    {
        public void Dispose() => pass?.Cancel();
    }

    /// <summary>What the command prints without <c>--json</c>, as on the Mac: the progress lines are on stderr, and only the timings
    /// (with <c>--timings</c>) go to stdout.</summary>
    internal static string? HumanOutput(JsonObject fields) => fields["timings"]?.ToJsonString();

    private static Task<Project> Transcribe(MediaInfo media, ParseResult arguments, ClaudeModeClock clock, CancellationToken ct) =>
        CliOperations.TranscribeMediaAsync(media, arguments, arguments.GetValue<string?>("--transcription-model"), false, true, clock, ct);

    private static async Task<(IReadOnlyList<ClipAutopilotMoment> Moments, string Model)> FindInWindowsAsync(ClipAutopilotRequest request,
        ClipFinder finder, ConnectorId id, string model, CancellationToken ct)
    {
        var transcript = request.Transcript;
        var preset = request.Note is null ? ClipPreset.Best : ClipPreset.Custom;
        var found = await finder.FindClipsAsync(new(transcript.Words, request.Edits.Corrections,
            request.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal), preset, request.Note, transcript.Language, id, model)
            { RecordingNotesBlock = request.RecordingNotesBlock, Notes = request.Notes }, null, ct).ConfigureAwait(false);
        var indices = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var index = 0; index < transcript.Words.Count; index++) indices.TryAdd(transcript.Words[index].Id, index);
        var moments = new List<ClipAutopilotMoment>();
        foreach (var clip in found.Clips)
        {
            if (!indices.TryGetValue(clip.StartWordId, out var start) || !indices.TryGetValue(clip.EndWordId, out var end) || start > end) continue;
            List<ClipProposal.Part>? parts = null;
            if (clip.Parts is { } ranges)
            {
                parts = [];
                foreach (var range in ranges)
                    if (indices.TryGetValue(range.StartWordId, out var first) && indices.TryGetValue(range.EndWordId, out var last) && first <= last)
                        parts.Add(new(first, last));
                if (parts.Count != ranges.Count) continue;
            }
            moments.Add(ClipAutopilotMoment.Found(new(start, end), clip.Title, clip.Reason, clip.Score) with
                { OrderedParts = parts, MissingFromTake = clip.NotInTake });
        }
        return (moments, found.Model);
    }

    /// <summary>The top clips planned at once on <paramref name="main"/> and <paramref name="lanes"/>. Each clip's edits are applied
    /// as they are ready; <paramref name="export"/> waits for the assembled series look. A clip whose plan failed is
    /// listed with the reason; the others go on. With <paramref name="frames"/> each request takes its clip's frames from the pass
    /// (<paramref name="images"/> sends them as pictures, else the text summary) and its opening scan starts beside it; a clip whose request
    /// carried frames gets the picture decisions for <paramref name="shapes"/> after the plan's own edits, and its JSON <c>frames</c> and
    /// <c>picture</c>.</summary>
    internal static async Task<(JsonArray Clips, string Model, Project Project)> PlanAndApplyAsync(Project start, ClipAutopilotRequest request,
        ILlmConnector main, IReadOnlyList<ILlmConnector> lanes, string model,
        LlmCatalog catalog, LlmRunner runner, string root, ClaudeModeClock clock, Action<string> line,
        Func<Project, string, int, Task<IReadOnlyList<string>>> export, CancellationToken ct,
        Media.Frames.VideoFramePass? frames, bool images, IReadOnlyList<ExportAspect>? shapes, string dataRoot)
    {
        IReadOnlyList<ExportAspect> exported = shapes ?? [ExportAspect.Portrait];
        var transcript = request.Transcript;
        var sent = new CliAutopilotFrames.Sent();
        var source = frames is null ? null
            : CliAutopilotFrames.Source(frames, transcript.Words, start.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal), images, clock, sent);
        var project = start;
        var service = new ClipAutopilotService(runner, catalog, root);
        var fonts = ClipAutopilotFonts.Load(root);
        var stickers = AskClaudePrompt.Load(root).Stickers;
        // A plan picks any look of the looks file at its amount, as on the Mac (looks spec §9.6).
        var looks = ClipLookLibrary.Load(root);
        var ready = Channel.CreateUnbounded<(int Clip, ClipAutopilotPlan Plan)>();
        void Progress(ClipAutopilotProgress progress)
        {
            switch (progress)
            {
                case ClipAutopilotProgress.Planning planning: clock.Begin(ClaudeModeStage.Plan, planning.Clip + 1); break;
                case ClipAutopilotProgress.Ready plan: clock.End(ClaudeModeStage.Plan, plan.Clip + 1); ready.Writer.TryWrite((plan.Clip, plan.Plan)); break;
                case ClipAutopilotProgress.Failed failed: clock.End(ClaudeModeStage.Plan, failed.Clip + 1); break;
            }
        }
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(ct);
        async Task<ClipAutopilotResult> PlanAsync()
        {
            try { return await service.PlanAsync(request, main, model, lanes, Progress, stop.Token, source).ConfigureAwait(false); }
            finally { ready.Writer.TryComplete(); }
        }
        var planning = PlanAsync();
        var clips = new SortedDictionary<int, JsonNode>();
        var exportOrder = new List<(int Index, string ClipId)>();
        try
        {
            await foreach (var (index, plan) in ready.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                if (clips.ContainsKey(index)) continue;
                ct.ThrowIfCancellationRequested();
                // The clip's opening scan ran beside its request; it is in hand before the clip is applied.
                if (sent.Of(index) is { } scanning) await scanning.Opening.ConfigureAwait(false);
                var clipId = Guid.NewGuid().ToString("D");
                var applyStart = clock.Elapsed;
                var operations = ClipAutopilotMapping.Operations(plan, clipId, project, fonts, stickers);
                var (applied, pending) = ClipAutopilotMapping.Apply(operations.Where(item => item.Decision != ClipAutopilotDecision.Look).ToArray(), project, looks: looks);
                project = applied;
                var music = CliMusic.AutopilotTrack(plan, clipId, project, start.Music, dataRoot);
                if (music is not null) project = MusicProject.Setting(music, clipId, project);
                // What the picture showed (ADR-R48): the same four decisions as Make it postable's rows.
                Core.Domain.Frames.ClipPicture.Decisions? picture = null;
                if (frames is not null && sent.Of(index) is { } shown)
                {
                    IReadOnlyList<Core.Domain.Frames.FrameObservation>? scan = null;
                    if (Core.Domain.Frames.ClipPicture.OpeningClip(project, clipId) is { } opening) scan = await frames.OpeningAsync(opening, ct).ConfigureAwait(false);
                    var inputs = new Core.Domain.Frames.ClipPicture.Inputs(shown.Frames, shown.Sentences, scan, exported, await frames.PitchBaselineAsync(ct).ConfigureAwait(false));
                    (project, picture) = Core.Domain.Frames.ClipPicture.Apply(plan, clipId, project, inputs);
                }
                clock.Record(ClaudeModeStage.Apply, index + 1, applyStart);
                line($"Clip {index + 1} ready: score {plan.Score}/10.");
                exportOrder.Add((index, clipId));
                clips[index] = new JsonObject
                {
                    ["rank"] = index + 1, ["clipId"] = clipId, ["title"] = plan.Title, ["score"] = plan.Score, ["verdict"] = plan.Verdict.Name(),
                    ["startWordId"] = transcript.Words[plan.StartWord].Id, ["endWordId"] = transcript.Words[plan.EndWord].Id,
                    ["music"] = (JsonNode?)CliMusic.Json(music) ?? JsonValue.Create("pending"),
                    ["pending"] = new JsonArray(pending.Where(item => music is null || item.Action is not ClipAutopilotAction.Music)
                        .Select(item => (JsonNode)JsonValue.Create(Decision(item.Decision))!).ToArray())
                };
                if (sent.Of(index) is { } carried)
                {
                    clips[index]["frames"] = CliAutopilotFrames.FramesJson(carried.Frames, plan);
                    if (picture is not null) clips[index]["picture"] = CliAutopilotFrames.PictureJson(picture, carried.Sentences, exported);
                }
            }
        }
        catch
        {
            await stop.CancelAsync().ConfigureAwait(false);
            try { await planning.ConfigureAwait(false); } catch (Exception) { }
            throw;
        }
        var outcome = await planning.ConfigureAwait(false);
        ct.ThrowIfCancellationRequested();
        foreach (var (index, clipId) in exportOrder)
        {
            var plan = outcome.Series.PlanAtInputIndex(index) ?? throw new InvalidOperationException("A streamed clip is missing from its series.");
            var look = plan.ClipLookChoice;
            var fix = look.Fix && sent.Of(index) is { } carried ? FrameLightSampling.Fix(carried.Frames.Frames, looks.Measure) : null;
            project = ClipControlsProject.SettingLookPreset(look.Id, look.Amount, fix, clipId, project, looks);
        }
        foreach (var (index, clipId) in exportOrder)
        {
            ct.ThrowIfCancellationRequested();
            var outputs = await export(project, clipId, index + 1).ConfigureAwait(false);
            clips[index]["outputs"] = new JsonArray(outputs.Select(path => (JsonNode)JsonValue.Create(path)!).ToArray());
        }
        for (var index = 0; index < request.Moments.Count; index++)
            if (!clips.ContainsKey(index)) clips[index] = new JsonObject { ["rank"] = index + 1, ["error"] = "planFailed" };
        return (new JsonArray(clips.Values.ToArray()), outcome.Model, project);
    }

    /// <summary>The decision's wire name, as the Mac's raw values: "rewrite", "music", "pauseCut".</summary>
    internal static string Decision(ClipAutopilotDecision decision)
    {
        var name = decision.ToString();
        return char.ToLowerInvariant(name[0]) + name[1..];
    }

    /// <summary>How the autopilot's exports run: the export command's input reader and encoder (injected in tests), and the clip checks.</summary>
    private sealed record ClipExportRoute(ExportInputReader? OpenExport, ExportPreparer? PrepareExport, ClipChecks? Checks);

    /// <summary>One clip in the clip style's caption look, through the export command's own path. With checks, its self-check (ADR-R49)
    /// starts as soon as it is written and runs beside the next clips' work.</summary>
    private static async Task<IReadOnlyList<string>> ExportClipAsync(Project project, string clipId, int rank, string outDir, string aspect, bool quiet,
        ClaudeModeClock clock, ClipExportRoute route, CancellationToken ct)
    {
        var projectPath = Path.Combine(outDir, $"autopilot-{clipId}.voxclip");
        await ServicesMergeAdapter.Projects().SaveAsync(project, projectPath, ct).ConfigureAwait(false);
        try
        {
            var output = Path.Combine(outDir, $"clip-{rank.ToString(CultureInfo.InvariantCulture)}-{aspect.Replace(':', 'x')}.mp4");
            var parsed = CliApplication.Parse(["--open", projectPath, "--export", output, "--clip", clipId, "--aspect", aspect, .. quiet ? new[] { "--quiet" } : []]);
            var start = clock.Elapsed;
            var prepared = await CliOperations.PrepareExportAsync(parsed, ct, route.OpenExport).ConfigureAwait(false);
            await CliOperations.WriteExportAsync(prepared, parsed, ct, route.PrepareExport).ConfigureAwait(false);
            clock.Record(ClaudeModeStage.Export, rank, start);
            route.Checks?.Start(rank, output, prepared);
            return [output];
        }
        finally { try { File.Delete(projectPath); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
    }
}
