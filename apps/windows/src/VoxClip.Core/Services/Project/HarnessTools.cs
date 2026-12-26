using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Services.VoiceLab;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.Project;

/// <summary>Project-scoped harness operations.</summary>
public enum HarnessTool
{
    /// <summary>Read a page of corrected transcript items.</summary>
    ReadTranscript,
    /// <summary>List clips and their parts.</summary>
    ReadClips,
    /// <summary>Read matched lines across recordings.</summary>
    ReadTakes,
    /// <summary>Read the clip's saved edit decisions.</summary>
    ReadDecisions,
    /// <summary>Read frames from the validated source.</summary>
    ReadFrames,
    /// <summary>Preview a timeline proposal.</summary>
    ProposeTimeline,
    /// <summary>Run the live timeline checks.</summary>
    Check,
    /// <summary>Search the free library and local Music folder.</summary>
    FindMusic,
    /// <summary>Quote a paid action without executing it.</summary>
    Offer,
    /// <summary>Describe an in-app panel link.</summary>
    PointTo
}

/// <summary>A frame decoded at the nearest source time.</summary>
/// <param name="Requested">Requested source seconds.</param>
/// <param name="Actual">Decoded source seconds.</param>
/// <param name="Jpeg">Base64-encoded JPEG.</param>
public sealed record HarnessFrame(double Requested, double Actual, string Jpeg);

/// <summary>The public tool reply and host-only data needed to use it.</summary>
/// <param name="Fields">Wire response fields.</param>
/// <param name="Frames">JPEGs sent out of band in MCP.</param>
/// <param name="Proposal">A validated sidecar document for the saved-file host.</param>
/// <param name="PreparedMusic">Free tracks to supply when reviewing the live proposal.</param>
public sealed record HarnessResult(JsonObject Fields, IReadOnlyList<HarnessFrame>? Frames = null, JsonObject? Proposal = null,
    IReadOnlyList<ProjectMusic>? PreparedMusic = null)
{
    internal IReadOnlyList<IReadOnlyDictionary<string, string>>? ReviewChecks { get; init; }
    internal IReadOnlyList<IReadOnlyList<AgentAlternates.ValidatedAlternate>>? Alternates { get; init; }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase)]
[JsonSerializable(typeof(ClipEffectRect?))]
[JsonSerializable(typeof(IReadOnlyList<HarnessTools.Recording>))]
[JsonSerializable(typeof(IReadOnlyList<TakeMatch.Beat>))]
[JsonSerializable(typeof(IReadOnlyList<TakeMatch.SoloRun>))]
[JsonSerializable(typeof(JsonElement))]
[JsonSerializable(typeof(MotionCue[]))]
[JsonSerializable(typeof(ProjectClipControls))]
[JsonSerializable(typeof(TimeRange))]
[JsonSerializable(typeof(WordKind))]
internal partial class HarnessJsonContext : JsonSerializerContext;

/// <summary>Dispatches tools against a supplied project snapshot without writing the project or staging a sidecar.</summary>
public static class HarnessTools
{
    private static readonly JsonElement Empty = JsonElement.Parse("{}");
    private static readonly HarnessJsonContext Wire = HarnessJsonContext.Default;

    /// <summary>Run one tool, using only the host-supplied services for frame decoding, checks and free music.</summary>
    public static async Task<HarnessResult> Call(HarnessTool tool, JsonElement arguments, ClipProject project, string? sharedRoot,
        string? projectPath = null, string? cache = null,
        Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames = null,
        HarnessMusicLibrary? musicLibrary = null, Func<ClipProject, string, IReadOnlyList<string>, JsonElement>? check = null,
        decimal? postableCap = null, bool chat = true, CancellationToken ct = default, StyleKit? styleKit = null,
        Func<IReadOnlyList<ClipAutopilotOperation>, ClipProject, IReadOnlyList<ClipAutopilotOperation>>? revisionIds = null)
    {
        if (arguments.ValueKind == JsonValueKind.Undefined) arguments = Empty;
        switch (tool)
        {
            case HarnessTool.ReadTranscript:
                HarnessTimeline.RequireObject(arguments, ["offset", "limit", "recordingKey"]);
                if (arguments.TryGetProperty("recordingKey", out var requested))
                {
                    var key = requested.ValueKind == JsonValueKind.String ? requested.GetString()! :
                        throw new HarnessException("Choose a recording key from read_clips.");
                    var source = HarnessRecording.Source(key, project);
                    var transcript = HarnessRecording.CachedTranscript(key, cache ?? DataLocations.Resolve().Cache) ?? throw HarnessRecording.Refusal(source);
                    project = HarnessRecording.Add(key, transcript, project);
                }
                return Transcript(project, Integer(arguments, "offset", 0, 0, long.MaxValue), (int)Integer(arguments, "limit", 200, 1, 500));
            case HarnessTool.ReadClips:
                HarnessTimeline.RequireObject(arguments, []);
                return Clips(project);
            case HarnessTool.ReadTakes:
                HarnessTimeline.RequireObject(arguments, []);
                var clock = ProjectClock.Build(project);
                var matches = TakeMatch.Build(clock);
                return new(new()
                {
                    ["beats"] = JsonSerializer.SerializeToNode(matches.Beats, Wire.IReadOnlyListBeat),
                    ["solo"] = JsonSerializer.SerializeToNode(matches.Solo, Wire.IReadOnlyListSoloRun),
                    ["recordings"] = JsonSerializer.SerializeToNode(Recordings(project, clock), Wire.IReadOnlyListRecording)
                });
            case HarnessTool.ReadDecisions:
                HarnessTimeline.RequireObject(arguments, ["clipId"]);
                return Decisions(project, arguments.TryGetProperty("clipId", out var clip) && clip.ValueKind == JsonValueKind.String ? clip.GetString() : null);
            case HarnessTool.ReadFrames:
                HarnessTimeline.RequireObject(arguments, ["times", "picture", "clipId", "proposal"]);
                if (FinishedPicture(arguments)) return FinishedNeedsMac(project, arguments);
                if (arguments.TryGetProperty("clipId", out _) || arguments.TryGetProperty("proposal", out _))
                    throw new HarnessException("Give clipId and proposal only with picture finished.");
                return await FramesAsync(project, arguments, projectPath, decodeFrames, ct).ConfigureAwait(false);
            case HarnessTool.ProposeTimeline:
                string? revises = null;
                IReadOnlyList<string?> labels = [];
                IReadOnlyList<IReadOnlyDictionary<string, string>>? reviewChecks = null;
                IReadOnlyList<IReadOnlyList<AgentAlternates.AlternateInput>> rawAlternates = [];
                if (chat) (arguments, revises, labels, reviewChecks, rawAlternates) = HarnessChatTools.Timeline(arguments);
                var timelines = HarnessTimeline.ReadSeries(arguments).Select(timeline =>
                    timeline.RecordingKey is { } key && HarnessRecording.CachedTranscript(key, cache ?? DataLocations.Resolve().Cache) is { } cached
                        ? timeline.PinRecordingTranscript(cached) : timeline).ToArray();
                var validatedAlternates = new List<IReadOnlyList<AgentAlternates.ValidatedAlternate>>();
                for (var index = 0; index < timelines.Length; index++)
                {
                    var items = index < rawAlternates.Count ? rawAlternates[index] : [];
                    var parsed = items.Select(item =>
                    {
                        var parsedTimeline = HarnessTimeline.Read(item.Timeline);
                        if (parsedTimeline.RecordingKey is { } key && HarnessRecording.CachedTranscript(key, cache ?? DataLocations.Resolve().Cache) is { } cached)
                            parsedTimeline = parsedTimeline.PinRecordingTranscript(cached);
                        return new AgentAlternates.ValidatedAlternate(parsedTimeline, item.Label, item.Checks);
                    }).ToArray();
                    validatedAlternates.Add(parsed);
                }
                var shared = sharedRoot ?? SharedResources.ResolveRoot();
                var requestedTracks = timelines.Concat(validatedAlternates.SelectMany(list => list.Select(item => item.Timeline)))
                    .Select(timeline => timeline.Proposal.Music?.TrackId).OfType<string>()
                    .Except(project.Music.Select(track => track.Id), StringComparer.Ordinal).Order(StringComparer.Ordinal);
                var imported = musicLibrary is null ? [] : await musicLibrary.PrepareAsync(requestedTracks, project.Id, ct).ConfigureAwait(false);
                var proposal = new HarnessProposal(timelines, project);
                var pricedActions = new JsonArray();
                var freeActions = new JsonArray();
                var refusals = new JsonArray();
                const string approval = "In VoxClip only; the app confirms the price for the open clip.";
                for (var index = 0; index < timelines.Length; index++)
                {
                    (ClipProject Project, IReadOnlyList<ClipAutopilotOperation> Operations, IReadOnlyList<ClipAutopilotOperation> Pending) review;
                    var key = timelines[index].RecordingKey;
                    var transcript = key is null ? null : HarnessRecording.CachedTranscript(key, cache ?? DataLocations.Resolve().Cache);
                    try { review = proposal.Review(project, shared, index, transcript, preview: true, preparedMusic: imported, styleKit: chat ? styleKit : null,
                        ids: revisionIds, asVersion: validatedAlternates[index].Count > 0); }
                    catch (HarnessTimelineEditException refusal)
                    {
                        refusals.Add((JsonNode)new JsonObject { ["timelineIndex"] = index, ["reason"] = refusal.Message });
                        continue;
                    }
                    if (validatedAlternates[index].Count > 0)
                    {
                        var targetClipId = proposal.ClipIdAt(index);
                        var mainLabel = index < labels.Count ? labels[index] : null;
                        var mainChecks = reviewChecks is not null && index < reviewChecks.Count ? reviewChecks[index] : new Dictionary<string, string>();
                        var versions = new List<AgentAlternates.VersionInput>
                        {
                            new(timelines[index], review.Project, review.Pending, mainLabel, mainChecks)
                        };
                        foreach (var alt in validatedAlternates[index])
                        {
                            var altProposal = new HarnessProposal([alt.Timeline], project);
                            var altKey = alt.Timeline.RecordingKey;
                            var altTranscript = altKey is null ? null : HarnessRecording.CachedTranscript(altKey, cache ?? DataLocations.Resolve().Cache);
                            (ClipProject Project, IReadOnlyList<ClipAutopilotOperation> Operations, IReadOnlyList<ClipAutopilotOperation> Pending) altReview;
                            try
                            {
                                altReview = altProposal.ReviewForClip(project, shared, targetClipId, 0, altTranscript, preview: true,
                                    preparedMusic: imported, styleKit: chat ? styleKit : null, ids: revisionIds, asVersion: true);
                            }
                            catch (HarnessException) { throw; }
                            catch (Exception) { throw new HarnessException("An alternate version isn't valid on its own."); }
                            versions.Add(new(alt.Timeline, altReview.Project, altReview.Pending, alt.Label, alt.Checks));
                        }
                        _ = AgentAlternates.Validate(versions, project, targetClipId);
                    }
                    if (key is not null) freeActions.Add((JsonNode)new JsonObject { ["kind"] = "useRecording", ["key"] = key, ["timelineIndex"] = index });
                    foreach (var operation in review.Pending.OrderBy(operation => operation.Decision == ClipAutopilotDecision.Music ? 0 : 1))
                    {
                        switch (operation.Action)
                        {
                            case ClipAutopilotAction.Music music:
                                pricedActions.Add((JsonNode)new JsonObject { ["kind"] = "generateMusic", ["prompt"] = music.Cue.Picked.Prompt,
                                    ["price"] = proposal.EstimatedMusicPrice(review.Project, shared, index), ["approval"] = approval, ["timelineIndex"] = index });
                                break;
                            case ClipAutopilotAction.Asset { Kind: "illustration" } asset:
                                pricedActions.Add((JsonNode)new JsonObject { ["kind"] = "generateIllustration", ["prompt"] = asset.Text,
                                    ["price"] = ClipIllustrationQuote.Load(shared).Price, ["approval"] = approval, ["timelineIndex"] = index });
                                break;
                            case ClipAutopilotAction.Asset asset:
                                freeActions.Add((JsonNode)new JsonObject { ["kind"] = "findSound", ["query"] = asset.Text, ["timelineIndex"] = index });
                                break;
                            case ClipAutopilotAction.Rewrite rewrite:
                                var estimate = VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsTextToSpeech, "eleven_multilingual_v2",
                                    VoiceLabTextLength.Length(rewrite.Text), 1, null, VoiceLabPrices.Load(shared));
                                pricedActions.Add((JsonNode)new JsonObject { ["kind"] = "rewrite", ["text"] = rewrite.Text,
                                    ["price"] = estimate.Usd is { } usd ? VoiceLabCostPresentation.Format(usd) : null, ["approval"] = approval, ["timelineIndex"] = index });
                                break;
                        }
                    }
                }
                var wire = proposal.ToJson();
                var response = new JsonObject { ["proposal"] = wire.DeepClone(), ["pricedActions"] = pricedActions, ["freeActions"] = freeActions };
                if (refusals.Count != 0) response["refusals"] = refusals;
                if (revises is not null) response["revises"] = revises;
                if (labels.Any(label => label is not null)) response["labels"] = new JsonArray([.. labels.Select(label => JsonValue.Create(label))]);
                var hasAlternates = validatedAlternates.Any(list => list.Count > 0);
                return new(response, Proposal: wire, PreparedMusic: imported) { ReviewChecks = reviewChecks, Alternates = hasAlternates ? validatedAlternates : null };
            case HarnessTool.Check:
                HarnessTimeline.RequireObject(arguments, ["clipId", "targets"]);
                var clipId = HarnessChatTools.Text(arguments, "clipId", 200) ?? throw new HarnessException("Unexpected or invalid text argument.");
                var targets = HarnessChatTools.Strings(arguments, "targets", 8, 32);
                var result = check is null ? CheckTimeline(project, clipId, targets, sharedRoot, projectPath)
                    : JsonSerializer.SerializeToNode(check(project, clipId, targets), Wire.JsonElement);
                return new(new() { ["checks"] = result });
            case HarnessTool.FindMusic:
                HarnessTimeline.RequireObject(arguments, ["mood", "lengthSeconds"]);
                var mood = HarnessChatTools.Text(arguments, "mood", 200) ?? throw new HarnessException("Unexpected or invalid text argument.");
                if (!arguments.TryGetProperty("lengthSeconds", out var field) || field.ValueKind != JsonValueKind.Number ||
                    !double.IsFinite(field.GetDouble()) || field.GetDouble() <= 0)
                    throw new HarnessException("Give a positive music length in seconds.");
                var tracks = musicLibrary is null ? [] : await musicLibrary.SearchAsync(mood, field.GetDouble(), ct).ConfigureAwait(false);
                var search = new JsonObject { ["tracks"] = new JsonArray([.. tracks]) };
                if (tracks.Count == 0)
                    search["hint"] = "No matching tracks were found. For generated music, call offer with kind generateMusic, the target clip ID and a brief. It quotes a price; only the creator can click to generate.";
                return new(search);
            case HarnessTool.Offer:
                HarnessTimeline.RequireObject(arguments, ["kind", "target", "brief", "words"]);
                return HarnessChatTools.Offer(arguments, project, sharedRoot ?? SharedResources.ResolveRoot(), postableCap);
            case HarnessTool.PointTo:
                HarnessTimeline.RequireObject(arguments, ["panel", "target", "url", "start", "end", "source"]);
                return HarnessChatTools.PointTo(arguments);
            default: throw new ArgumentOutOfRangeException(nameof(tool));
        }
    }

    private static HarnessResult Transcript(ClipProject project, long offset, int limit)
    {
        var clock = ProjectClock.Build(project);
        var words = clock.Words;
        var first = (int)Math.Min(offset, words.Count);
        var count = Math.Min(limit, words.Count - first);
        var cut = project.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal);
        var page = Enumerable.Range(first, count).Select(index =>
        {
            var word = words[index];
            var region = clock.RegionOf(word.Id);
            return new JsonObject { ["index"] = index, ["id"] = word.Id, ["kind"] = JsonSerializer.SerializeToNode(word.Kind, Wire.WordKind),
                ["start"] = word.Start, ["end"] = word.End, ["recording"] = region?.Label, ["recordingKey"] = region?.Key,
                ["text"] = project.Edits.Corrections.GetValueOrDefault(word.Id, word.Text), ["cut"] = cut.Contains(word.Id) };
        });
        return new(new() { ["words"] = new JsonArray([.. page]), ["total"] = words.Count,
            ["nextOffset"] = first + count < words.Count ? first + count : (int?)null, ["language"] = clock.Transcript?.Language,
            ["recordings"] = JsonSerializer.SerializeToNode(Recordings(project, clock), Wire.IReadOnlyListRecording) });
    }

    private static HarnessResult Clips(ClipProject project)
    {
        var clock = ProjectClock.Build(project);
        var indices = clock.Words.Select((word, index) => (word.Id, index))
            .ToDictionary(item => item.Id, item => (int?)item.index, StringComparer.Ordinal);
        var clips = project.Edits.Clips.Select(clip => new JsonObject
        {
            ["id"] = clip.Id, ["title"] = clip.Title, ["selected"] = clip.Selected,
            ["startWord"] = indices.GetValueOrDefault(clip.StartWordId), ["endWord"] = indices.GetValueOrDefault(clip.EndWordId),
            ["kind"] = clip.Kind == StoryClipKind.Showreel ? "showreel" : clip.Parts is null ? "stretch" : "story",
            ["parts"] = new JsonArray([.. clip.PlayParts.Where(part => indices.ContainsKey(part.StartWordId) && indices.ContainsKey(part.EndWordId))
                .Select(part =>
                {
                    var region = clock.RegionOf(part.StartWordId);
                    return new JsonObject { ["startWord"] = indices[part.StartWordId], ["endWord"] = indices[part.EndWordId],
                        ["recording"] = region?.Label, ["recordingKey"] = region?.Key };
                })]),
            ["sourceSpan"] = ClipControlsProject.SourceSpan(clip.Id, project) is { } span
                ? JsonSerializer.SerializeToNode(new TimeRange(span.Start, span.End), Wire.TimeRange) : null
        });
        var footageSources = (project.Media.AdditionalSources ?? []).Where(source => source.Video is not null).Select(source => new JsonObject
        {
            ["sourceKey"] = source.FootageKey, ["duration"] = source.DurationSeconds, ["name"] = Path.GetFileName(source.AbsolutePath)
        });
        return new(new() { ["projectId"] = project.Id, ["clips"] = new JsonArray([.. clips]), ["footageSources"] = new JsonArray([.. footageSources]),
            ["recordings"] = JsonSerializer.SerializeToNode(Recordings(project, clock), Wire.IReadOnlyListRecording) });
    }

    internal sealed record Recording(string Key, string Label, double DurationSeconds, int? FirstWord, int? LastWord, bool Transcribed, double GainDb);

    internal static JsonObject CheckTimeline(ClipProject project, string clipId, IReadOnlyList<string> names, string? sharedRoot, string? projectPath)
    {
        CaptionStyleLibrary? library = null;
        if (sharedRoot is not null)
        {
            try { library = CaptionStyleLibrary.Load(sharedRoot); }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException or VoxClipException) { }
        }
        HashSet<string> missing = new(StringComparer.Ordinal);
        if (projectPath is not null)
        {
            var primaryDirectory = Path.GetDirectoryName(project.Media.Source.AbsolutePath);
            var projectDirectory = Path.GetDirectoryName(Path.GetFullPath(projectPath))!;
            var references = (project.Media.AdditionalSources ?? []).Prepend(project.Media.Source);
            foreach (var (reference, index) in references.Select((reference, index) => (reference, index)))
            {
                if (File.Exists(reference.AbsolutePath) ||
                    (reference.RelativePath is { } relative && File.Exists(Path.Combine(projectDirectory, relative))) ||
                    (index > 0 && primaryDirectory is not null && File.Exists(Path.Combine(primaryDirectory, Path.GetFileName(reference.AbsolutePath))))) continue;
                missing.Add(reference.ContentKey);
            }
        }
        var captions = project.CaptionsFor(clipId);
        var lines = TimelineCheck.Run(project, clipId, new(names, frame => library?.Resolve(captions, frame), missing));
        var result = new JsonArray();
        foreach (var line in lines)
        {
            var fields = new JsonObject { ["rule"] = line.Rule, ["severity"] = line.Severity, ["text"] = line.Text };
            if (line.Fix is not null) fields["fix"] = line.Fix;
            result.Add((JsonNode)fields);
        }
        return new() { ["ok"] = !lines.Any(line => line.Severity == "blocker"), ["lines"] = result };
    }

    private static IReadOnlyList<Recording> Recordings(ClipProject project, ProjectClock clock)
    {
        var sources = project.Media.AdditionalSources ?? [];
        var spoken = project.Media.SpokenSources ?? [];
        var next = 0;
        var recordings = clock.Regions.Select(region =>
        {
            var primary = region.Prefix.Length == 0;
            var duration = primary ? project.Media.Source.DurationSeconds : sources.First(source => source.ContentKey == region.Key).DurationSeconds;
            var count = primary ? project.Transcript?.Words.Count : spoken.First(source => source.SourceKey == region.Key).Transcript.Words.Count;
            var first = next;
            next += count ?? 0;
            return new Recording(region.Key, region.Label, duration, next > first ? first : null, next > first ? next - 1 : null, count is not null, region.GainDb);
        }).ToList();
        var keys = clock.Regions.Select(region => region.Key).ToHashSet(StringComparer.Ordinal);
        recordings.AddRange(sources.Where(source => !keys.Contains(source.ContentKey)).Select(source =>
            new Recording(source.ContentKey, ProjectClock.Label(source), source.DurationSeconds, null, null, false, 0)));
        return recordings;
    }

    private static HarnessResult Decisions(ClipProject project, string? clipId)
    {
        var clip = project.Edits.Clips.FirstOrDefault(clip => clip.Id == clipId)
            ?? throw new HarnessException("Choose a clip id from read_clips.");
        var result = project.Ai.Results.FirstOrDefault(item => item.Id == clip.AiResultId);
        var found = result is not null && clip.AiClipIndex is >= 0 and var index && index < result.Clips.Count ? result.Clips[index] : null;
        return new(new()
        {
            ["clipId"] = clipId, ["title"] = clip.Title, ["findReason"] = found?.Reason, ["openingLeadInSeconds"] = clip.LeadInSeconds,
            ["timeline"] = TimelineDecisions.Read(project, clipId),
            ["controls"] = ClipControlsProject.Controls(clipId, project) is { } controls ? JsonSerializer.SerializeToNode(controls, Wire.ProjectClipControls) : null,
            ["captionStyle"] = project.CaptionsFor(clipId).StyleId,
            ["musicTracks"] = new JsonArray([.. project.Music.Select(item => new JsonObject { ["id"] = item.Id, ["title"] = item.Title, ["clipId"] = item.ClipId })]),
            ["effects"] = new JsonArray([.. project.ClipEffects.Select(ClipEffect.Parse).Where(effect => effect.ClipId == clipId).Select(effect => new JsonObject
            {
                ["id"] = effect.Id, ["kind"] = effect.Kind, ["start"] = effect.Start, ["end"] = effect.End, ["text"] = effect.Text,
                ["rect"] = JsonSerializer.SerializeToNode(effect.Rect, Wire.NullableClipEffectRect)
            })]),
            ["zooms"] = JsonSerializer.SerializeToNode(project.MotionCues.Where(cue => cue.ClipID == clipId).ToArray(), Wire.MotionCueArray)
        });
    }

    /// <summary>The Mac app's words for a finished frame on Windows, which has no route to draw one yet.</summary>
    public const string FinishedNeedsMacText = "This step needs VoxClip for Mac: the finished picture of a clip isn't available on Windows.";

    private static bool FinishedPicture(JsonElement arguments)
    {
        if (!arguments.TryGetProperty("picture", out var picture)) return false;
        return picture.ValueKind == JsonValueKind.String ? picture.GetString() switch
        {
            "finished" => true,
            "source" => false,
            _ => throw new HarnessException("Choose source or finished for picture.")
        } : throw new HarnessException("Choose source or finished for picture.");
    }

    /// <summary>A finished frame is drawn only by the Mac app: the shape of the arguments is checked first, in the Mac's order
    /// (<c>shared/fixtures/agent-chat/finished-shape-cases.json</c>), and then the call answers that it needs the Mac.</summary>
    private static HarnessResult FinishedNeedsMac(ClipProject project, JsonElement arguments)
    {
        if (!arguments.TryGetProperty("times", out var requested) || requested.ValueKind != JsonValueKind.Array ||
            requested.GetArrayLength() is < 1 or > 4 ||
            requested.EnumerateArray().Any(item => item.ValueKind != JsonValueKind.Number || !double.IsFinite(item.GetDouble()) || item.GetDouble() < 0))
            throw new HarnessException("Give one to four project times inside a recording.");
        var named = arguments.TryGetProperty("clipId", out var clip);
        if (named && clip.ValueKind != JsonValueKind.String) throw new HarnessException("Choose a clip id from read_clips.");
        var proposed = arguments.TryGetProperty("proposal", out var proposal);
        if (proposed && (proposal.ValueKind != JsonValueKind.String || proposal.GetString() is not { Length: > 0 and <= 200 }))
            throw new HarnessException("Name a proposal that propose_timeline returned.");
        // A proposal can name a clip only it adds, so the clip must already be saved only when no proposal comes along.
        if (!proposed && (!named || project.Edits.Clips.All(item => item.Id != clip.GetString())))
            throw new HarnessException("Choose a clip id from read_clips.");
        var result = new JsonObject { ["picture"] = "finished", ["frames"] = new JsonArray(), ["needsMac"] = FinishedNeedsMacText };
        if (named) result["clipId"] = clip.GetString();
        return new(result);
    }

    private static async Task<HarnessResult> FramesAsync(ClipProject project, JsonElement arguments, string? projectPath,
        Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames, CancellationToken ct)
    {
        const string invalidTime = "Give one to four project times inside a recording.";
        if (!arguments.TryGetProperty("times", out var requested) || requested.ValueKind != JsonValueKind.Array ||
            requested.GetArrayLength() is < 1 or > 4)
            throw new HarnessException(invalidTime);
        var clock = ProjectClock.Build(project);
        var rate = (double)clock.SampleRate;
        var targets = requested.EnumerateArray().Select((item, index) =>
        {
            if (item.ValueKind != JsonValueKind.Number) throw new HarnessException(invalidTime);
            var time = item.GetDouble();
            var region = clock.Regions.FirstOrDefault(region => region.OffsetSamples / rate <= time && time < region.EndSample / rate)
                ?? throw new HarnessException(invalidTime);
            return (Index: index, Time: time, region.Key, Offset: region.OffsetSamples / rate);
        }).ToArray();
        if (decodeFrames is null) throw new HarnessException("Preview frames aren’t available in this host.");
        var indexedFrames = new List<(int Index, HarnessFrame Frame)>(targets.Length);
        foreach (var group in targets.GroupBy(target => target.Key, StringComparer.Ordinal))
        {
            var source = project.Media.Source.ContentKey == group.Key ? project.Media.Source :
                project.Media.AdditionalSources?.FirstOrDefault(source => source.ContentKey == group.Key);
            if (source is null) throw new HarnessException("The project's source video is missing. Relink it in VoxClip.");
            var mediaPath = await ResolveSourceAsync(source, projectPath, ct).ConfigureAwait(false);
            var decoded = decodeFrames(mediaPath, group.Select(target => target.Time - target.Offset).ToArray(), ct);
            indexedFrames.AddRange(group.Zip(decoded, (target, frame) =>
                (target.Index, new HarnessFrame(target.Time, target.Offset + frame.Actual, frame.Jpeg))));
        }
        var frames = indexedFrames.OrderBy(item => item.Index).Select(item => item.Frame).ToArray();
        return new(new() { ["frames"] = new JsonArray([.. frames.Select(frame => new JsonObject
            { ["requested"] = frame.Requested, ["actual"] = frame.Actual })]) }, frames);
    }

    private static async Task<string> ResolveSourceAsync(MediaReference source, string? projectPath, CancellationToken ct)
    {
        var candidates = new List<string> { source.AbsolutePath };
        if (projectPath is not null && source.RelativePath is { Length: > 0 } relative && !Path.IsPathRooted(relative) && !relative.Contains(':') && !relative.Contains('\\'))
            candidates.Add(Path.Join(Path.GetDirectoryName(projectPath), relative));
        var store = new ProjectStore();
        foreach (var candidate in candidates)
        {
            ct.ThrowIfCancellationRequested();
            if (!Path.IsPathFullyQualified(candidate) || source.SizeBytes <= 0 ||
                Path.GetExtension(candidate).ToLowerInvariant() is not (".mp4" or ".mov" or ".m4v")) continue;
            try
            {
                var full = HarnessInbox.CanonicalLocalPath(candidate, allowLinks: false);
                var info = new FileInfo(full);
                if (info.Exists && info.Length == source.SizeBytes &&
                    await store.ComputeContentKeyAsync(full, null, ct).ConfigureAwait(false) == source.ContentKey) return full;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or HarnessException) { }
        }
        throw new HarnessException("The project's source video is missing. Relink it in VoxClip.");
    }

    private static long Integer(JsonElement arguments, string name, long fallback, long minimum, long maximum)
    {
        if (!arguments.TryGetProperty(name, out var field)) return fallback;
        if (field.ValueKind == JsonValueKind.Number)
        {
            if (field.TryGetInt64(out var exact) && exact >= minimum && exact <= maximum) return exact;
            var number = field.GetDouble();
            if (double.IsInteger(number) && number >= minimum && number < 9223372036854775808d && number <= maximum) return (long)number;
        }
        throw new HarnessException("The page offset or size is out of range.");
    }
}
