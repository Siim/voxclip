using System.Collections.Immutable;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Clips;
using TranscriptModel = VoxClip.Core.Domain.Transcript.Transcript;
namespace VoxClip.Core.Domain.Editing;

/// <summary>Derived gap, never stored; editing §2.4.</summary>
public sealed record Pause(string Id, int AfterIndex, double Start, double End, double Duration, string Label);

/// <summary>Manual or accepted-model clip origin; editing §2.5.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<ClipOrigin>))]
public enum ClipOrigin
{
    /// <summary>Manual selection.</summary>
    [JsonStringEnumMemberName("manual")] Manual,
    /// <summary>Accepted clip candidate.</summary>
    [JsonStringEnumMemberName("ai")] Ai
}

/// <summary>Optional label for a multi-part clip; never used for playback.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<StoryClipKind>))]
public enum StoryClipKind
{
    /// <summary>A story told in the chosen order.</summary>
    [JsonStringEnumMemberName("story")] Story,
    /// <summary>A collection of highlights.</summary>
    [JsonStringEnumMemberName("showreel")] Showreel
}

/// <summary>Picture transition into a story part. A missing value is a cut.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<JoinTransition>))]
public enum JoinTransition
{
    /// <summary>A plain cut, omitted from saved projects.</summary>
    [JsonStringEnumMemberName("cut")] Cut,
    /// <summary>Blend directly into the next part.</summary>
    [JsonStringEnumMemberName("dissolve")] Dissolve,
    /// <summary>Fade through black.</summary>
    [JsonStringEnumMemberName("dipBlack")] DipBlack,
    /// <summary>Fade through white.</summary>
    [JsonStringEnumMemberName("dipWhite")] DipWhite,
    /// <summary>Push the outgoing picture aside.</summary>
    [JsonStringEnumMemberName("push")] Push,
    /// <summary>Accelerate the push around the join.</summary>
    [JsonStringEnumMemberName("whip")] Whip
}

/// <summary>One inclusive source range in play order, with stable identity and optional face reframe.</summary>
public sealed record ClipPart(string Id, string StartWordId, string EndWordId,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ReframeSettings? Reframe = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? TakeReason = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] JoinTransition? Transition = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? TransitionSeconds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? AudioOffsetSeconds = null);

/// <summary>One inclusive range in a persisted AI suggestion.</summary>
public sealed record ClipWordRange(string StartWordId, string EndWordId,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? TakeReason = null);

/// <summary>Inclusive word-id range; editing §2.5 and project schema. A range never rewrites cuts. <paramref name="LeadInSeconds"/>
/// (schema v4, ADR-R48 part 2) opens the clip up to 0.6 s before its first word, inside the pause before it (never across the
/// word before); omitted when null. Moving the clip's first word drops it.</summary>
public sealed record ClipRange(string Id, string StartWordId, string EndWordId, string? Title,
    ClipOrigin Origin, string? AiResultId, int? AiClipIndex, bool Selected,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? LeadInSeconds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<ClipPart>? Parts = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] StoryClipKind? Kind = null)
{
    /// <summary>The verdict for the clip's planned speech, when checked.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ClipListenThroughVerdict? ListenThrough { get; init; }

    /// <summary>Exact bounds displaced by a line version change, kept for switching back.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public IReadOnlyList<ClipWordRange>? DisplacedVersions { get; init; }
    /// <summary>Clip-local pacing cuts and creator restorations, keyed by pause ID.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public IReadOnlyDictionary<string, bool>? PacingPauseCuts { get; init; }
    internal ImmutableHashSet<string> ManualPacingRecutIds { get; init; } = ImmutableHashSet<string>.Empty;
    internal IReadOnlyDictionary<string, bool>? StoryPartPacingPauseCuts { get; init; }
    internal IReadOnlyDictionary<string, bool>? PlaybackPacingPauseCuts => StoryPartPacingPauseCuts ?? (PlayParts.Count > 1 ? PacingPauseCuts : null);

    /// <summary>Ordered playback ranges; synthesizes one part for an ordinary clip.</summary>
    [JsonIgnore] public IReadOnlyList<ClipPart> PlayParts => Parts is { Count: > 0 } ? Parts : [new(Id, StartWordId, EndWordId)];

    /// <summary>Resolve ordered ranges to inclusive transcript indices, or null for invalid references or overlap.</summary>
    public IReadOnlyList<(int Start, int End)>? PlayPartIndices(IReadOnlyList<TimedWord> words) =>
        StoryClips.Indices(PlayParts.Select(part => (part.StartWordId, part.EndWordId)), words);
}

/// <summary>Immutable editor snapshot; editing §2.5.</summary>
public sealed record EditState(TranscriptModel Transcript, IReadOnlyList<Pause> Pauses, double PauseThresholdSeconds,
    double PauseKeepSeconds, IReadOnlySet<string> CutWordIds, IReadOnlySet<string> CutPauseIds,
    IReadOnlyDictionary<string, string> Corrections, IReadOnlyList<ClipRange> Clips, string? ActiveClipId)
{
    internal IReadOnlySet<string> KeptPauseIds { get; init; } = new HashSet<string>(StringComparer.Ordinal);

    /// <summary>Inline markers and effective cut IDs for the open transcript.</summary>
    public (IReadOnlyList<Pause> Pauses, IReadOnlySet<string> CutIds) TranscriptPauseMarkers()
    {
        var clip = Clips.FirstOrDefault(clip => clip.Id == ActiveClipId);
        if (clip?.Parts is not { Count: > 1 } || clip.PacingPauseCuts is not { Count: > 0 } pacing ||
            clip.PlayPartIndices(Transcript.Words) is not { } parts) return (Pauses, CutPauseIds);
        var paced = StoryClips.PacingPauses(Transcript.Words, ProjectClock).Where(pause =>
            pacing.ContainsKey(pause.Id) && parts.Any(part => pause.AfterIndex >= part.Start && pause.AfterIndex < part.End)).ToArray();
        var detected = Pauses.Select(pause => pause.Id).ToHashSet(StringComparer.Ordinal);
        var cuts = paced.Where(pause => pacing[pause.Id] && !KeptPauseIds.Contains(pause.Id)).Select(pause => pause.Id);
        return (Pauses.Concat(paced.Where(pause => !detected.Contains(pause.Id))).ToArray(), CutPauseIds.Concat(cuts).ToHashSet(StringComparer.Ordinal));
    }
    /// <summary>Present when the editor snapshot uses the joined recording clock.</summary>
    [JsonIgnore] public ProjectClock? ProjectClock { get; internal init; }
    /// <summary>Stored cut edges (editing §5.10): later word id to that recording's local seconds; the planner reads them.</summary>
    public IReadOnlyDictionary<string, double> CutEdges { get; init; } = System.Collections.ObjectModel.ReadOnlyDictionary<string, double>.Empty;
}

/// <summary>One undoable change to the spoken recordings or the clip's ordered parts.</summary>
public abstract record RecordingEdit
{
    private RecordingEdit() { }
    /// <summary>Promote a known companion into a spoken recording.</summary>
    public sealed record AddSpokenSource(string Key, TranscriptModel Transcript, string? Label = null, double? GainDb = null) : RecordingEdit;
    /// <summary>Remove an unreferenced recording from the clock, not from media.</summary>
    public sealed record RemoveSpokenSource(string Key) : RecordingEdit;
    /// <summary>Insert after a part, or append when none is specified.</summary>
    public sealed record AddPart(string ClipId, ClipPart Part, string? AfterPartId = null) : RecordingEdit;
    /// <summary>Move after a part, or to the start when none is specified.</summary>
    public sealed record MovePart(string ClipId, string PartId, string? AfterPartId) : RecordingEdit;
    /// <summary>Remove the part from the clip's play order.</summary>
    public sealed record RemovePart(string ClipId, string PartId) : RecordingEdit;
    /// <summary>Change the part's bounds within its recording.</summary>
    public sealed record TrimPart(string ClipId, string PartId, string StartWordId, string EndWordId) : RecordingEdit;
    /// <summary>Replace a part with a version from a different recording.</summary>
    public sealed record SwapTake(string ClipId, string PartId, string StartWordId, string EndWordId, string? TakeReason = null) : RecordingEdit;
    /// <summary>Make a clip from the recording's kept sentences.</summary>
    public sealed record StartFromRecording(string Key) : RecordingEdit;
    /// <summary>Replace the current take of a beat with the aligned words from another recording.</summary>
    public sealed record UseLineVersion(string ClipId, string BeatId, string Key) : RecordingEdit;
    /// <summary>Insert words after an anchor in the clip, or append when the anchor is null.</summary>
    public sealed record InsertLine(string ClipId, string Key, string StartWordId, string EndWordId, string? AfterWordId = null) : RecordingEdit;
}

/// <summary>Explicit planner kind; editing §2.6. Never infer from an id.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<EditSegmentKind>))]
public enum EditSegmentKind
{
    /// <summary>Transcript item.</summary>
    [JsonStringEnumMemberName("word")] Word,
    /// <summary>Derived pause.</summary>
    [JsonStringEnumMemberName("pause")] Pause,
    /// <summary>Exact cut interval, always cut.</summary>
    [JsonStringEnumMemberName("range")] Range
}

/// <summary>Pure planner input; editing §2.6.</summary>
public sealed record EditSegment(string Id, EditSegmentKind Kind, WordKind? WordKind, string? Text, double Start, double End, bool Cut)
{
    /// <summary>A stored cut edge (editing §5.10) that replaces a cut word's padded start, in clock seconds.</summary>
    public double? CutStart { get; init; }
    /// <summary>A stored cut edge that replaces a cut word's padded end, in clock seconds.</summary>
    public double? CutEnd { get; init; }
}

/// <summary>Half-open source sample interval; editing §2.7.</summary>
public readonly record struct MediaInterval(long StartSample, long EndSample);

/// <summary>One edited-timeline join and sample fade lengths; architecture §5.3.</summary>
public readonly record struct Join(long OutSample, long FadeOutLen, long FadeInLen);

/// <summary>Sample-exact immutable plan; editing §2.7 and §7. win-editing implements the math in place.</summary>
public sealed record EditPlan(double SampleRate, long TotalSamples, IReadOnlyList<MediaInterval> Cuts,
    IReadOnlyList<MediaInterval> Kept, long OutputSamples, IReadOnlyList<Join> Joins)
{
    private readonly double sampleRate = SampleRate;
    private readonly long totalSamples = TotalSamples;
    private readonly IReadOnlyList<MediaInterval> kept = Kept;
    private long outputSamples = NormalizeOutputSamples(Kept, OutputSamples);
    private IReadOnlyList<Join> joins = NormalizeJoins(SampleRate, TotalSamples, Kept, Joins);
    private GainPart[] gainParts = BuildGainParts(SampleRate, TotalSamples, Kept, []);
    private SourceMapEntry[] sourceIndex = EditingPlanner.SourceIndex(Kept);

    /// <summary>Native audio sample rate. A record copy rebuilds its gain table when changed.</summary>
    public double SampleRate { get => sampleRate; init { sampleRate = value; RebuildDerived(); } }
    /// <summary>Source sample count.</summary>
    public long TotalSamples { get => totalSamples; init { totalSamples = value; RebuildDerived(); } }
    /// <summary>Kept source intervals. A record copy rebuilds its gain table when changed.</summary>
    public IReadOnlyList<MediaInterval> Kept { get => kept; init { kept = value; RebuildDerived(); } }
    /// <summary>Kept sample count; supplied legacy values are normalized, editing §2.7.</summary>
    public long OutputSamples { get => outputSamples; init { } }
    /// <summary>Joins derived from kept intervals and source bounds, editing §2.7.</summary>
    public IReadOnlyList<Join> Joins { get => joins; init { } }

    /// <summary>Output sample at the start of each nonempty part after the first.</summary>
    [JsonIgnore] public IReadOnlyList<long> PartSeams { get; init; } = [];
    internal IReadOnlyList<string?> JoinPartIds { get; init; } = [];
    private readonly IReadOnlyList<MediaInterval>? recordingRegions;
    [JsonInclude, JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    internal IReadOnlyList<MediaInterval>? RecordingRegions { get => recordingRegions; init { recordingRegions = value; RebuildDerived(); } }
    internal IReadOnlyList<long> RecordingSeams => RecordingRegions is null ? [] : EditingPlanner.RecordingSeams(
        Kept.Select((span, index) => (span, gainParts[index].Start)), RecordingRegions, entry => entry.span.StartSample, entry => entry.Start);
    internal IReadOnlyList<long> CaptionSeams => RecordingRegions is null ? PartSeams : PartSeams.Concat(RecordingSeams).Distinct().Order().ToArray();

    private void RebuildDerived()
    {
        outputSamples = Kept.Sum(part => part.EndSample - part.StartSample);
        joins = EditingPlanner.BuildJoins(SampleRate, TotalSamples, Kept, RecordingRegions ?? []);
        gainParts = BuildGainParts(SampleRate, TotalSamples, Kept, RecordingRegions ?? []);
        sourceIndex = EditingPlanner.SourceIndex(Kept);
    }

    private static long NormalizeOutputSamples(IReadOnlyList<MediaInterval> intervals, long supplied)
    {
        var derived = intervals.Sum(part => part.EndSample - part.StartSample);
        return derived;
    }

    private static IReadOnlyList<Join> NormalizeJoins(double rate, long total, IReadOnlyList<MediaInterval> intervals, IReadOnlyList<Join> supplied)
    {
        var derived = EditingPlanner.BuildJoins(rate, total, intervals, []);
        return derived;
    }

    private readonly record struct GainPart(long Start, long End, long FadeIn, long FadeOut);

    private static GainPart[] BuildGainParts(double rate, long total, IReadOnlyList<MediaInterval> intervals, IReadOnlyList<MediaInterval> regions)
    {
        var parts = new GainPart[intervals.Count];
        long offset = 0;
        for (var index = 0; index < intervals.Count; index++)
        {
            var interval = intervals[index];
            var length = interval.EndSample - interval.StartSample;
            var (fadeIn, fadeOut) = EditingPlanner.Fades(rate, total, interval, regions);
            parts[index] = new(offset, offset + length, fadeIn, fadeOut);
            offset += length;
        }
        return parts;
    }

    /// <summary>Output duration; editing §2.7.</summary>
    public double Duration => OutputSamples / SampleRate;
    /// <summary>Source to edited time; editing §7.4.</summary>
    public double MapTime(double source) => MapTime(source, false);
    internal double MapTime(double source, bool end)
    {
        var sample = EditingMath.ClampSample(double.IsFinite(source) ? source : 0, SampleRate, TotalSamples);
        var probe = end && PartSeams.Count > 0 && sample > 0 ? sample - 1 : sample;
        var index = EditingPlanner.FindSource(sourceIndex, probe, entry => entry.Source.StartSample);
        if (index < 0) return 0;
        var entry = sourceIndex[index];
        return Math.Min(entry.OutputEnd, entry.OutputStart + sample - entry.Source.StartSample) / SampleRate;
    }
    /// <summary>Edited to source time; editing §7.4.</summary>
    public double SourceTime(double edited)
    {
        var remaining = EditingMath.ClampSample(double.IsFinite(edited) ? edited : 0, SampleRate, OutputSamples);
        for (var index = 0; index < Kept.Count; index++)
        {
            var part = Kept[index];
            var length = part.EndSample - part.StartSample;
            if (remaining < length) return (part.StartSample + remaining) / SampleRate;
            remaining -= length;
        }
        return TotalSamples / SampleRate;
    }
    /// <summary>Find the half-open source cut without rounding the probe, editing §7.5.</summary>
    public MediaInterval? CutContaining(double source)
    {
        for (var index = 0; index < Cuts.Count; index++)
        {
            var cut = Cuts[index];
            if (cut.StartSample / SampleRate <= source && source < cut.EndSample / SampleRate) return cut;
        }
        return null;
    }
    /// <summary>Sample-exact gain shared by preview/export; architecture §5.3.</summary>
    public double JoinGain(long sample) => JoinGain(sample, null);

    /// <summary>Gain after omitting the fades at seams replaced by audio crossfades.</summary>
    public double JoinGain(long sample, IReadOnlySet<long>? replacingSeams)
    {
        if (sample < 0 || sample >= OutputSamples) return 1;
        var lower = 0;
        var upper = gainParts.Length;
        while (lower < upper)
        {
            var middle = lower + (upper - lower) / 2;
            if (gainParts[middle].End <= sample) lower = middle + 1;
            else upper = middle;
        }
        if (lower == gainParts.Length) return 1;
        var part = gainParts[lower];
        var relative = sample - part.Start;
        var length = part.End - part.Start;
        var gain = 1.0;
        if (relative < part.FadeIn && replacingSeams?.Contains(part.Start) != true) gain = gain * relative / part.FadeIn;
        if (length - 1 - relative < part.FadeOut && replacingSeams?.Contains(part.End) != true) gain = gain * (length - 1 - relative) / part.FadeOut;
        return (float)gain;
    }
}

/// <summary>Edited-timeline word, derived and never stored; editing §2.8.</summary>
public sealed record CaptionWord(string Id, string Text, double Start, double End,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? StartsPart = null);

/// <summary>Editor operations; editing §6. Reducers are pure and one operation is one undo step.</summary>
public abstract record EditOperation
{
    /// <summary>Flip one word or pause cut by lookup, not id prefix; editing §6.3.</summary>
    public sealed record Toggle(string Id) : EditOperation;
    /// <summary>Toggle all selected word/pause ids as one undo step; editing §6.3.</summary>
    public sealed record CutSelection(IReadOnlyList<string> Ids) : EditOperation;
    /// <summary>Uncut selected word/pause ids; editing §6.3.</summary>
    public sealed record RestoreSelection(IReadOnlyList<string> Ids) : EditOperation;
    /// <summary>Set cut state of selected items.</summary>
    public sealed record SetWordCuts(IReadOnlyList<string> Ids, bool Cut) : EditOperation;
    /// <summary>Set cut state of pauses.</summary>
    public sealed record SetPauseCuts(IReadOnlyList<string> Ids, bool Cut) : EditOperation;
    /// <summary>Replace a clip's pacing cuts as one edit.</summary>
    public sealed record SetClipPacingPauseCuts(string Id, IReadOnlyDictionary<string, bool>? Cuts) : EditOperation;
    /// <summary>Restore changed pacing keys when their current value still matches the operation.</summary>
    public sealed record RestoreClipPacingPauseCuts(string Id, IReadOnlyDictionary<string, (bool? Before, bool? After)> Changes) : EditOperation;
    /// <summary>Apply caption correction without moving timings.</summary>
    public sealed record Correct(string Id, string Text) : EditOperation;
    /// <summary>Cut fillers using current corrected text.</summary>
    public sealed record CutFillers : EditOperation;
    /// <summary>Cut detected pauses.</summary>
    public sealed record TightenPauses : EditOperation;
    /// <summary>Restore cuts but keep corrections and clips.</summary>
    public sealed record RestoreCuts : EditOperation;
    /// <summary>Select a range layer, or the full edit.</summary>
    public sealed record SetActiveClip(string? Id) : EditOperation;
    /// <summary>Add an inclusive range.</summary>
    public sealed record AddClip(ClipRange Clip) : EditOperation;
    /// <summary>Add new result ranges in one Find clips undo step; editing §6.3 and AI §11.8.</summary>
    public sealed record AddAiClips(string ResultId, IReadOnlyList<AiClip> Clips, IReadOnlyList<StoryClipKind?>? Kinds = null) : EditOperation;
    /// <summary>Move inclusive clip edges without changing cuts; editing §6.3.</summary>
    public sealed record UpdateClip(string Id, int StartIndex, int EndIndex) : EditOperation;
    /// <summary>Replace the ordered parts and recompute the hull as one edit.</summary>
    public sealed record SetClipParts(string Id, IReadOnlyList<ClipPart> Parts) : EditOperation;
    /// <summary>Make an ordinary clip from a part without changing the cut set.</summary>
    public sealed record MakeClipOfPart(string ClipId, string PartId) : EditOperation;
    /// <summary>Set trimmed title or clear it; editing §6.3.</summary>
    public sealed record RenameClip(string Id, string? Title) : EditOperation;
    /// <summary>Set the export checkbox only; editing §6.3.</summary>
    public sealed record SetClipSelected(string Id, bool Selected) : EditOperation;
    /// <summary>Delete one range layer.</summary>
    public sealed record RemoveClip(string Id) : EditOperation;
    /// <summary>Set retained pause breath in seconds; editing §6.3.</summary>
    public sealed record SetPauseKeep(double Seconds) : EditOperation;
    /// <summary>Re-derive pauses and prune missing pause ids; editing §6.3.</summary>
    public sealed record SetPauseThreshold(double Seconds) : EditOperation;
    /// <summary>Replace imported source words and clear transcript-dependent edits, editing §10.5.</summary>
    public sealed record ReplaceTranscript(TranscriptModel Transcript) : EditOperation;
    /// <summary>Replace unclear stretches with newly transcribed words in source time.</summary>
    public sealed record MergeTranscribedSpots(IReadOnlyDictionary<string, IReadOnlyList<TimedWord>> Recovered) : EditOperation;
}

/// <summary>Scoped counts and action gates, without product copy; editing §6.4.</summary>
public sealed record EditSummary(int FillerCount, int CutWordCount, int PauseCount, int CutPauseCount,
    bool CanCutFillers, bool CanTighten, bool HasEdits, bool CanExport);

/// <summary>Pure edit reducers and planner entry points; editing §6–7.</summary>
public static class EditingEngine
{
    /// <summary>Restore the persisted edit subset, or null without a transcript; editing §10.4 and plan W3.</summary>
    public static EditState? FromProject(Project project) => EditingProject.FromProject(project);
    /// <summary>Store only persistent editing fields and prune removed clip captions; editing §10.4–10.7 and plan W3.</summary>
    public static Project ApplyToProject(Project project, EditState state) => EditingProject.ApplyToProject(project, state);
    /// <summary>Apply one operation with project-wide paid-work and placement checks.</summary>
    public static Project ApplyEditing(Project project, EditOperation operation)
    {
        if (FromProject(project) is not { } state) return project;
        var changed = Reduce(state, operation, project);
        if (ReferenceEquals(state, changed)) return project;
        var result = ApplyToProject(project, changed);
        return operation is EditOperation.SetClipParts set && project.Media.SpokenSources is not null &&
            changed.Clips.Count > state.Clips.Count && changed.ActiveClipId is { } copy
            ? RecordingEdits.RecordCopy(result, copy, set.Id) : result;
    }

    /// <summary>Reduce one operation using the project for paid-work and placement checks.</summary>
    public static EditState Reduce(EditState state, EditOperation operation, Project project) =>
        EditingSession.Reduce(state, operation, project.Ai.Results, project, project.Media.SpokenSources is null ? "story" : "copy");
    /// <summary>Compute scoped counts and gates without changing the snapshot; editing §6.4.</summary>
    public static EditSummary Summarize(EditState state) => EditingSession.Summarize(state);
    /// <summary>Reduce one undoable operation.</summary>
    public static EditState Reduce(EditState state, EditOperation operation) => EditingSession.Reduce(state, operation);
    /// <summary>Reduce with project AI-reference and batch validation, editing §6.3.</summary>
    public static EditState Reduce(EditState state, EditOperation operation, IReadOnlyList<AiResult> aiResults) => EditingSession.Reduce(state, operation, aiResults);
    /// <summary>Build ranges on the source sample grid.</summary>
    public static EditPlan BuildEditPlan(IReadOnlyList<EditSegment> segments, double duration, double sampleRate, double pauseKeepSeconds = 0.15)
        => EditingPlanner.Build(segments, duration, sampleRate, pauseKeepSeconds);
    /// <summary>Resolve clip heads/tails and explicit segment kinds.</summary>
    public static IReadOnlyList<EditSegment> BuildSegments(EditState state, double duration) => EditingSession.BuildSegments(state);
    /// <summary>Words for captions after cuts and corrections.</summary>
    public static IReadOnlyList<CaptionWord> CaptionWords(EditState state, EditPlan plan) => CaptionCopy(BuildSegments(state, plan.TotalSamples / plan.SampleRate), plan);

    /// <summary>Build the selected clip or the full take, respecting ordered parts.</summary>
    public static EditPlan BuildPlan(EditState state, double duration, double rate) =>
        state.Clips.FirstOrDefault(clip => clip.Id == state.ActiveClipId) is { Parts: not null } story
            ? BuildStoryPlan(state, story, duration, rate)
            : EditingPlanner.BuildScopedPlan(BuildSegments(state, duration), state, duration, rate);

    /// <summary>Build a story by concatenating its single-range plans on the same sample grid.</summary>
    public static EditPlan BuildStoryPlan(EditState state, ClipRange clip, double duration, double rate) =>
        EditingPlanner.BuildStoryPlan(state, clip, duration, rate);
    /// <summary>Derive transcript copy from current speech text, never split a multi-word correction, editing §6.5.</summary>
    public static string TranscriptText(EditState state)
        => string.Join(" ", state.Transcript.Words.Where(word => word.Kind == Shared.WordKind.Word).Select(word => state.Corrections.GetValueOrDefault(word.Id, word.Text)));
    /// <summary>Pre-rounding cut bounds by original segment index (identity, not value), editing §7.3.</summary>
    public static TimeRange CutRange(IReadOnlyList<EditSegment> segments, int index, double duration, double pauseKeepSeconds = 0.15)
        => EditingPlanner.CutRange(segments, index, duration, pauseKeepSeconds);
    /// <summary>Map valid kept speech words independently, preserving corrected text exactly, editing §7.6.</summary>
    public static IReadOnlyList<CaptionWord> CaptionCopy(IReadOnlyList<EditSegment> segments, EditPlan plan)
        => plan.CaptionSeams.Count > 0 ? EditingPlanner.StoryCaptions(segments, plan)
            : segments.Where(segment => segment.Kind == EditSegmentKind.Word && (segment.WordKind ?? Shared.WordKind.Word) == Shared.WordKind.Word && !segment.Cut && EditingPlanner.Valid(segment))
                .Select(segment => new CaptionWord(segment.Id, segment.Text ?? "", plan.MapTime(segment.Start), plan.MapTime(segment.End))).Where(word => word.End > word.Start).ToArray();
}

/// <summary>Immutable undo/redo snapshots; editing §6.</summary>
public sealed record EditHistory(EditState Present, IReadOnlyList<EditState> UndoStack, IReadOnlyList<EditState> RedoStack)
{
    /// <summary>Commit a single undo step.</summary>
    public EditHistory Apply(EditOperation operation) => Record(EditingEngine.Reduce(Present, operation));
    /// <summary>Commit one step with the project's current AI-reference context, editing §6.3.</summary>
    public EditHistory Apply(EditOperation operation, IReadOnlyList<AiResult> aiResults) => Record(EditingEngine.Reduce(Present, operation, aiResults));
    private EditHistory Record(EditState next) => ReferenceEquals(next, Present) ? this : new(next, UndoStack.TakeLast(499).Append(Present).ToArray(), []);
    /// <summary>Restore previous snapshot.</summary>
    public EditHistory Undo() => UndoStack.Count == 0 ? this : new(UndoStack[^1], UndoStack.Take(UndoStack.Count - 1).ToArray(), RedoStack.Append(Present).ToArray());
    /// <summary>Restore next snapshot.</summary>
    public EditHistory Redo() => RedoStack.Count == 0 ? this : new(RedoStack[^1], UndoStack.TakeLast(499).Append(Present).ToArray(), RedoStack.Take(RedoStack.Count - 1).ToArray());
}
