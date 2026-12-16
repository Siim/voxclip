using System.Globalization;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.App.ViewModels;

/// <summary>An exact stretch of the timeline (issue #41): what a Ctrl+drag with Snap off (or Alt held) leaves, or I and O set
/// there. Frame-rounded, in the recording's own seconds, with the recording's key when the project has several (#31). A
/// selection, never part of the project. Twin of the Mac <c>TimelineRange</c>.</summary>
internal sealed record TimelineExactRange(string? Recording, double Start, double End);
internal sealed record TimelineScrubRange(Project Project, TimelineExactRange Range);
internal sealed record TimelineDragOrigin(Project Project, int Anchor, int End, TimelineScrubRange? Range,
    (double Start, double End)? AskRange, TimelineSeek Playhead, RenderTimeline? Clock);

/// <summary>Playhead steps on the timeline (issue #41): , and . move one frame with nothing selected.</summary>
internal static class TimelinePrecision
{
    /// <summary>The previous or next frame on the 1/<paramref name="fps"/> grid from <paramref name="time"/> (axis seconds).</summary>
    internal static double FrameStep(double time, double fps, int direction)
    {
        if (!double.IsFinite(fps) || fps <= 0) fps = 30;
        var frame = time * fps;
        var next = direction < 0 ? Math.Ceiling(frame - 1e-6) - 1 : Math.Floor(frame + 1e-6) + 1;
        return next / fps;
    }

    /// <summary>Where the next step starts: the last step's target while the playhead still reads where that step began (its seek
    /// has not landed) or within half a frame of the target (the preview reported a decoded frame time a little off the grid),
    /// so a held key keeps stepping. Otherwise the playhead.</summary>
    internal static double StepOrigin(double playhead, double fps, (double From, double To)? last)
    {
        if (!double.IsFinite(fps) || fps <= 0) fps = 30;
        return last is { } step && (Math.Abs(playhead - step.From) < 1e-9 || Math.Abs(playhead - step.To) < 0.5 / fps) ? step.To : playhead;
    }
}

// Exact positions on the timeline (issue #41, step 1): the playhead steps by frame and by word boundary, and an exact range can
// be marked, played and used. Words stay the unit that cuts. Twin of the Mac EditorModel+TimelineRange.
public sealed partial class EditorViewModel
{
    /// <summary>With nothing selected: how to select, and the reason each range action is disabled. Windows drags scrub, so the
    /// word drag is Ctrl+drag (design §5.2).</summary>
    internal const string TimelineRangeHint = "Ctrl+drag across the waveform to select words. Turn Snapping off for an exact range.";
    internal const string TimelineCutRangeReason = "Exact cuts are coming. Turn Snapping on to cut words.";
    internal const string TimelineMakeClipHelp = "Clip edges follow words";
    internal const string TimelineAlreadyCutReason = "Everything selected is already cut.";
    internal const string TimelinePlayRangeCutReason = "This range is all cut, so nothing plays.";
    private const string TimelineNotReady = "The timeline is not ready to edit.";

    private TimelineExactRange? exactRange;
    private string? exactRangeScope;

    /// <summary>The exact range, or null. The words wholly inside it are selected underneath; any other word or item selection
    /// replaces it. A selection, so no undo step.</summary>
    internal TimelineExactRange? ExactRange => exactRange;

    /// <summary>Why the last range action was refused, shown inline in the timeline's edit bar; any selection change clears it.</summary>
    internal string? TimelineRangeMessage { get; private set; }

    /// <summary>Play range: the page seeks to In and plays, stopping at Out (project clock; the page maps both onto the preview's
    /// timeline with <see cref="TimelineRangePlayback"/>).</summary>
    internal event EventHandler<TimeRange>? TimelineRangePlayRequested;

    /// <summary>The take's frame rate: the grid the item nudge uses (TimelineEdits frames), 30 when unknown.</summary>
    internal double TimelineFrameRate => project.Media.Source.Video?.FrameRate is { } fps && double.IsFinite(fps) && fps > 0 ? fps : 30;

    private bool CanEditTimeline => HasTranscript && !IsReadOnly && !Busy && !isLeaving;

    /// <summary>The exact range on the project clock, or null.</summary>
    internal TimeRange? ExactRangeSource => exactRange is { } range ? OnProjectClock(range) : null;

    private TimeRange? OnProjectClock(TimelineExactRange range)
    {
        if (range.Recording is not { } key) return new(range.Start, range.End);
        if (RecordingClock is not { } clock || clock.Regions.FirstOrDefault(region => region.Key == key) is not { } region) return null;
        var offset = (double)region.OffsetSamples / clock.SampleRate;
        return new(offset + range.Start, offset + range.End);
    }

    /// <summary>What the edit bar's range actions act on, on the project clock: the exact range, else the selected words.</summary>
    internal TimeRange? TimelineActionRange => ExactRangeSource ?? (HasSelection ? new TimeRange(Words[SelectionStart].Start, Words[SelectionEnd].End) : null);

    /// <summary>The open scope's word spans: the clip's parts, or every word.</summary>
    private IReadOnlyList<(int Start, int End)> TimelineScopeSpans() => Words.Count == 0 ? [] :
        ActiveClip is { } clip ? clip.PlayPartIndices(Words) ?? [] : [(0, Words.Count - 1)];

    /// <summary>The open clip's parts on the project clock, in play order, or none without a clip.</summary>
    private TimeRange[] TimelineScopeRanges()
    {
        var spans = TimelineScopeSpans();
        if (ActiveClip is not { } clip || spans.Count == 0) return [];
        return spans.Select((span, index) => EditingAlgorithms.ClipTimes(Words, span.Start, span.End, index == 0 ? clip.LeadInSeconds : null))
            .Select(range => new TimeRange(range.Start, Math.Min(range.End, ProjectClockDuration))).ToArray();
    }

    /// <summary>The scope on the project clock around <paramref name="time"/>: the story part there (else the nearest), the
    /// clip's play range, or the whole take.</summary>
    private TimeRange TimelineScopeBounds(double time)
    {
        var ranges = TimelineScopeRanges();
        if (ranges.Length == 0) return new(0, ProjectClockDuration);
        if (ranges.Length == 1) return ranges[0];
        return ranges.FirstOrDefault(range => range.Start <= time && time <= range.End) is { End: > 0 } inside ? inside
            : ranges.MinBy(range => Math.Min(Math.Abs(range.Start - time), Math.Abs(range.End - time)));
    }

    // MARK: Playhead steps

    /// <summary>⇧, / ⇧. with nothing selected: the previous or next word start or end in the scope from <paramref name="source"/>,
    /// compared on the axis <paramref name="toAxis"/> maps to; with <paramref name="skipCuts"/> (Edited) folded words are skipped,
    /// as ← and → skip them. <paramref name="from"/> is the playhead on the axis when the caller knows it (a story's Edited playhead,
    /// where one source sample can end one part and start another), else <paramref name="toAxis"/> of the source. Null when there is
    /// none.</summary>
    internal double? TimelineWordBoundary(double source, int direction, Func<double, double> toAxis, bool skipCuts, double? from = null)
    {
        var current = from ?? toAxis(source);
        double? best = null;
        var bestAxis = 0.0;
        var cuts = state?.CutWordIds;
        foreach (var (first, last) in TimelineScopeSpans())
            for (var index = first; index <= last; index++)
            {
                var word = Words[index];
                if (skipCuts && cuts?.Contains(word.Id) == true) continue;
                foreach (var edge in new[] { word.Start, word.End })
                {
                    var time = toAxis(edge);
                    var better = direction > 0 ? time > current + 1e-6 && (best is null || time < bestAxis) : time < current - 1e-6 && (best is null || time > bestAxis);
                    if (better) { best = edge; bestAxis = time; }
                }
            }
        return best;
    }

    // MARK: The exact range

    /// <summary>Marks <paramref name="start"/>–<paramref name="end"/> (project clock) as the exact range, rounded to frames, kept
    /// inside the recording at <paramref name="anchor"/> and the story part there (or <paramref name="part"/>, its index in play order,
    /// when the caller knows it: a part's first sample can be the last of the part that touches it in the take), at least one frame
    /// long, and selects the words wholly inside it. An edge at that part's start or end stays on it, though it is off the frame grid.
    /// Returns false, clearing the range, when it can't be kept.</summary>
    internal bool SetExactRange(double start, double end, double anchor, int? part = null)
    {
        if (!double.IsFinite(start) || !double.IsFinite(end) || !double.IsFinite(anchor) || Words.Count == 0) { ClearExactRange(); return false; }
        var parts = IsStoryClip ? TimelineScopeRanges() : [];
        TimeRange? scope = parts.Length == 0 ? null : part is { } index && index >= 0 && index < parts.Length ? parts[index] : TimelineScopeBounds(anchor);
        // Where the part's first or last word is cut, a range inside what it plays (as every range marked on Edited is) stays inside that,
        // so a frame at the part's start or end holds sound rather than the cut before or after it.
        if (scope is { } whole && TimelineKeptSpan(whole) is { } kept && kept.End - kept.Start >= 1 / TimelineFrameRate - 1e-9 &&
            kept.Start - kept.Sample <= Math.Min(start, end) && Math.Max(start, end) <= kept.End + kept.Sample) scope = new(kept.Start, kept.End);
        if (scope is { } bounds) { start = Math.Clamp(start, bounds.Start, bounds.End); end = Math.Clamp(end, bounds.Start, bounds.End); }
        string? key = null;
        double offset = 0, spanEnd = ProjectClockDuration;
        if (HasSeveralRecordings && RecordingClock is { } clock)
        {
            var sample = Math.Clamp((long)Math.Floor(anchor * clock.SampleRate), 0, Math.Max(0, clock.TotalSamples - 1));
            if (clock.RegionAt(sample) is not { } region) { ClearExactRange(); return false; }
            key = region.Key;
            offset = (double)region.OffsetSamples / clock.SampleRate;
            spanEnd = (double)region.EndSample / clock.SampleRate;
        }
        var fps = TimelineFrameRate;
        var length = spanEnd - offset;
        // Both edges stay in the story part, in the recording's own seconds: the nearest frame can lie in a part that touches it in the
        // take. An edge within a sample of the part's start or end stays on it, though it is off the frame grid, so Out at a part's end
        // plays the part's last sample.
        var low = scope is { } inPart ? Math.Clamp(inPart.Start - offset, 0, length) : 0;
        var high = scope is { } toPart ? Math.Clamp(toPart.End - offset, low, length) : length;
        var sampleLength = 1 / (TimelineScopePlan()?.SampleRate ?? 48000);
        double Local(double time) => Math.Clamp(time, offset, spanEnd) - offset;
        bool AtStart(double time) => scope is not null && Local(time) <= low + sampleLength;
        bool AtEnd(double time) => scope is not null && Local(time) >= high - sampleLength;
        double Frame(double time) => AtStart(time) ? low : AtEnd(time) ? high
            : Math.Clamp(Math.Round(Local(time) * fps, MidpointRounding.AwayFromZero) / fps, low, high);
        double first = Math.Min(start, end), last = Math.Max(start, end);
        var lower = Frame(first); var upper = Frame(last);
        // Shorter than a frame (rounding met, or the part's edge cut it short): the frame the marked stretch's middle is in, moved inside
        // the part (or recording), so at a part's end In grows backward rather than Out into the next part, and an edge on the part's
        // start or end stays there. Nothing when the part is shorter than a frame.
        var step = 1 / fps;
        if (upper - lower < step - 1e-9)
        {
            if (high - low < step - 1e-9) { ClearExactRange(); return false; }
            var middle = Local((start + end) / 2);
            lower = AtStart(first) ? low : Math.Clamp(Math.Floor(middle * fps + 1e-9) / fps, low, Math.Max(low, high - step));
            upper = AtEnd(last) ? high : Math.Min(high, lower + step);
        }
        StoreExactRange(new(key, lower, upper), new(offset + lower, offset + upper));
        return true;
    }

    private void StoreExactRange(TimelineExactRange range, TimeRange source)
    {
        exactRange = range;
        exactRangeScope = state?.ActiveClipId;
        SelectWordsInside(source);
    }

    /// <summary>The stretch of story part <paramref name="part"/> (project clock) the scope's plan plays, from its first kept sample to
    /// the end of its last (the part's own edge where that is within a sample of it), with the plan's sample length. Null when none of
    /// it plays.</summary>
    private (double Start, double End, double Sample)? TimelineKeptSpan(TimeRange part)
    {
        if (TimelineScopePlan() is not { } plan) return null;
        var sample = 1 / plan.SampleRate;
        double? lower = null, upper = null;
        foreach (var kept in plan.Kept)
        {
            var start = Math.Max(part.Start, kept.StartSample * sample);
            var end = Math.Min(part.End, kept.EndSample * sample);
            if (end - start <= sample) continue;
            lower = Math.Min(lower ?? start, start);
            upper = Math.Max(upper ?? end, end);
        }
        if (lower is not { } low || upper is not { } high) return null;
        return (low <= part.Start + sample ? part.Start : low, high >= part.End - sample ? part.End : high, sample);
    }

    /// <summary>The plan the preview plays the scope with, for the current edit state (null when it can't be built). Gestures ask on
    /// every pointer move; the plan only changes with the edit state.</summary>
    private EditPlan? TimelineScopePlan()
    {
        if (state is not { } current) return null;
        if (scopePlanCache is { } cached && ReferenceEquals(cached.State, current)) return cached.Plan;
        EditPlan? plan;
        try { plan = ExportRenderInput.Plan(ExportRenderInput.Media(project), current); }
        catch (VoxClipException) { plan = null; }
        scopePlanCache = (current, plan);
        return plan;
    }
    private (EditState State, EditPlan? Plan)? scopePlanCache;

    /// <summary>A Ctrl+drag from <paramref name="anchor"/> to <paramref name="head"/> (times on the timeline's axis, kept within 0 to
    /// <paramref name="duration"/>) as an exact range; <paramref name="toSource"/> maps an axis time to the project clock. On Edited
    /// (<paramref name="edited"/>) a range ending at a seam ends before the closed cut, and in a story on either axis one ending at a
    /// part's end ends in that part, not where the next part starts. A story's range stays in the part the drag began in, found just
    /// inside the drag on the axis (<paramref name="story"/>'s band there): a part's first sample can be the last of the part that touches
    /// it in the take. The drag stops at that band's edges before either end maps to the take, as the part beside it on the axis can lie
    /// anywhere in the take.</summary>
    internal bool SetExactRangeByDrag(double anchor, double head, double duration, Func<double, double> toSource, bool edited, double sampleRate,
        TimelineStory? story)
    {
        anchor = Math.Clamp(anchor, 0, duration); head = Math.Clamp(head, 0, duration);
        var lower = Math.Min(anchor, head);
        var upper = Math.Max(anchor, head);
        var inside = IsStoryClip ? anchor + Math.Sign(head - anchor) * Math.Min(1e-3, (upper - lower) / 2) : anchor;
        int? part = null;
        var sample = 1 / sampleRate;
        if (IsStoryClip && story?.Bands(edited) is { Count: > 0 } bands)
        {
            var band = bands.FirstOrDefault(item => inside < item.Range.End) ?? bands[^1];
            lower = Math.Clamp(lower, band.Range.Start, band.Range.End); upper = Math.Clamp(upper, band.Range.Start, band.Range.End);
            // Nothing left at the band's end (the drag began there and ran on past it): from the sample before, so the frame is the
            // part's last on the axis, not one in a cut that closes after it on Edited.
            if (upper <= lower && upper >= band.Range.End) lower = Math.Max(band.Range.Start, upper - sample);
            part = band.Part.Number - 1;
        }
        var start = toSource(lower);
        var end = (edited || IsStoryClip) && upper > lower ? toSource(Math.Max(lower, upper - sample)) + sample : toSource(upper);
        return SetExactRange(Math.Min(start, end), Math.Max(start, end), toSource(inside), part);
    }

    /// <summary>Esc on the timeline: the range and the words under it go. False when there was no range.</summary>
    internal bool ClearExactRange()
    {
        if (exactRange is null) return false;
        DropExactRange();
        SetSelectionIndices(-1, -1);
        return true;
    }

    internal TimelineScrubRange? CaptureScrubRange() => exactRange is { } range ? new(Project, range) : null;

    private TimelineSeek DragPlayhead(TimelineStory? story) =>
        PendingShowCutsSeek ?? new(SourceTime, story?.PreviewClock is not null ? TimelineEditedTime : null);

    internal TimelineDragOrigin CaptureTimelineDrag(TimelineStory? story) =>
        new(Project, selectionAnchor, selectionEnd, CaptureScrubRange(), AskClaudeTimeRange, DragPlayhead(story), story?.PreviewClock);

    internal void RestoreTimelineDrag(TimelineDragOrigin saved, TimelineStory? story, Action<TimelineSeek> seek)
    {
        if (!ReferenceEquals(saved.Project, Project)) return;
        if (exactRange != saved.Range?.Range)
        {
            if (saved.Range is { } range) RestoreExactRange(range);
            else DropExactRange();
        }
        if (selectionAnchor != saved.Anchor || selectionEnd != saved.End)
            SetSelectionIndices(saved.Anchor, saved.End);
        if (AskClaudeTimeRange != saved.AskRange) SetAskClaudeTimeRange(saved.AskRange);
        var target = saved.Playhead;
        if (target.ShowCutsPosition is null && !ReferenceEquals(saved.Clock, story?.PreviewClock))
            target = target with { Edited = null };
        if (target != DragPlayhead(story)) seek(target);
    }

    /// <summary>Puts back the stored range without rounding its edges again, if the scrub's project is still current.</summary>
    internal void RestoreExactRange(TimelineScrubRange saved)
    {
        if (!ReferenceEquals(saved.Project, Project)) return;
        var range = saved.Range;
        if (Words.Count != 0 && OnProjectClock(range) is { } source) StoreExactRange(range, source);
    }

    /// <summary>Forgets the range (and the Ask Claude range it set) without touching the words.</summary>
    private bool DropExactRange()
    {
        if (exactRange is null) return false;
        exactRange = null;
        if (AskClaudeTimeRange is not null) SetAskClaudeTimeRange(null);
        return true;
    }

    /// <summary>⇧-click at <paramref name="point"/> (a time on the timeline's axis; <paramref name="toSource"/> maps it to the project
    /// clock): the range or word selection out to it. <paramref name="exact"/> (Snap off, or Alt or N held) keeps an exact range at frame
    /// grain; otherwise the selection becomes whole words. In a story an exact range stays in its part: the click stops at that part's
    /// band on the axis (<paramref name="story"/>'s, Edited with <paramref name="edited"/>) before it maps to the take, as a drag does, since
    /// the part beside it on the axis can lie anywhere in the take.</summary>
    internal bool ExtendTimelineSelection(double point, bool exact, Func<double, double> toSource, bool edited, double sampleRate, TimelineStory? story)
    {
        if (TimelineActionRange is not { } current || !double.IsFinite(point)) return false;
        var middle = (current.Start + current.End) / 2;
        int? part = null;
        var ranges = exact && IsStoryClip ? TimelineScopeRanges() : [];
        var index = ranges.Length == 0 ? -1 : Array.IndexOf(ranges, TimelineScopeBounds(middle));
        if (index >= 0 && story?.Bands(edited).FirstOrDefault(item => item.Part.Number - 1 == index) is { } band)
        {
            // At the band's end, from the sample before it: the part's last sample can be the first of the part that touches it.
            var at = Math.Clamp(point, band.Range.Start, band.Range.End);
            point = at >= band.Range.End && at > band.Range.Start ? toSource(at - 1 / sampleRate) + 1 / sampleRate : toSource(at);
            part = index;
        }
        else point = toSource(point);
        point = ClampProjectTime(point);
        double lower = current.Start, upper = current.End;
        if (point < lower) lower = point;
        else if (point > upper) upper = point;
        else if (point - lower < upper - point) lower = point;
        else upper = point;
        if (exact) return SetExactRange(lower, upper, middle, part);
        if (SnapToScopeWords(new(lower, upper)) is not { } words) return false;
        DropExactRange();
        SetSelectionIndices(words.First, words.Last);
        return true;
    }

    /// <summary>I or O with timeline focus: the range's In or Out at the playhead, on the frame grid. Without a range, or when
    /// the new edge passes the other one, the other edge is the scope's start or end (the playhead's story part). <paramref name="part"/>
    /// is that part's index in play order where the timeline shows the playhead (<see cref="TimelineStory.PartAt"/>): on a part's first
    /// sample, which can end the part that touches it in the take, the source time alone can't tell them apart. On Edited
    /// (<paramref name="edited"/>) that part runs from its first kept sample to its last, as its first or last word can be cut.</summary>
    internal bool SetTimelineRangeEdge(bool start, TimelineStory? story, bool edited) =>
        SetExactRangeEdge(start, story?.PartAt(StoryPlayhead(story, edited), edited), edited);

    internal bool SetExactRangeEdge(bool start, int? part = null, bool edited = false)
    {
        if (Words.Count == 0) return false;
        var parts = IsStoryClip && part is not null ? TimelineScopeRanges() : [];
        int? shown = part is { } index && index >= 0 && index < parts.Length ? index : null;
        var scope = shown is { } at ? parts[at] : TimelineScopeBounds(ClampProjectTime(SourceTime));
        if (edited && shown is not null && TimelineKeptSpan(scope) is { } kept) scope = new(kept.Start, kept.End);
        var playhead = Math.Clamp(SourceTime, scope.Start, scope.End);
        var current = ExactRangeSource;
        var lower = start ? playhead : current is { } before && before.Start < playhead ? before.Start : scope.Start;
        var upper = start ? current is { } after && after.End > playhead ? after.End : scope.End : playhead;
        if (upper <= lower) return false;
        var inside = Math.Min(1e-3, (upper - lower) / 2);
        return SetExactRange(lower, upper, start ? playhead + inside : playhead - inside, shown);
    }

    /// <summary>The words wholly inside <paramref name="range"/> in the scope, as a drag selects them, with the range kept.</summary>
    private void SelectWordsInside(TimeRange range)
    {
        int first = -1, last = -1;
        foreach (var (start, end) in TimelineScopeSpans())
            for (var index = start; index <= end; index++)
            {
                if (Words[index].Start < range.Start - 1e-6 || Words[index].End > range.End + 1e-6) continue;
                if (first < 0) first = index;
                last = index;
            }
        SetAskClaudeTimeRange((range.Start, range.End));
        SetSelectionIndices(first, last);
    }

    /// <summary>Selects words <paramref name="first"/>–<paramref name="last"/> (or nothing for -1) without moving the playhead,
    /// keeping the exact range.</summary>
    private void SetSelectionIndices(int first, int last)
    {
        var previous = (SelectionStart, SelectionEnd);
        selectionAnchor = first;
        selectionEnd = first < 0 ? -1 : last;
        TimelineRangeMessage = null;
        RewriteSelectionRevision++;
        if (CorrectionWordId is not null && previous != (SelectionStart, SelectionEnd)) EndCorrection();
        OnPropertyChanged(nameof(HasSelection));
        OnPropertyChanged(nameof(SelectionText));
        SelectionChanged?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>The words <paramref name="range"/> runs between: each edge snaps to the nearest word start or end in the scope (and
    /// the recording of its middle), as a drag with Snap on does; with <paramref name="overlapping"/>, only to the words the range
    /// reaches into, and null when it reaches none.</summary>
    private (int First, int Last)? SnapToScopeWords(TimeRange range, bool overlapping = false)
    {
        var region = HasSeveralRecordings ? RecordingClock?.LocalTime((range.Start + range.End) / 2)?.Key : null;
        var candidates = TimelineScopeSpans().SelectMany(span => Enumerable.Range(span.Start, span.End - span.Start + 1))
            .Where(index => region is null || RecordingOf(index)?.Key == region)
            .Where(index => !overlapping || Words[index].Start < range.End && Words[index].End > range.Start).ToArray();
        if (candidates.Length == 0) return null;
        var first = candidates.MinBy(index => Math.Abs(Words[index].Start - range.Start));
        var last = candidates.MinBy(index => Math.Abs(Words[index].End - range.End));
        if (first <= last) return (first, last);
        var middle = (range.Start + range.End) / 2;
        var nearest = candidates.MinBy(index => Math.Abs((Words[index].Start + Words[index].End) / 2 - middle));
        return (nearest, nearest);
    }

    // MARK: Readout

    /// <summary>The toolbar's range readout, "0.43 s · 12:04.10–12:04.53": its length and its In and Out in the recording's own time.</summary>
    internal string? ExactRangeReadout => ExactRangeReadoutParts is { } parts ? parts.Length + " · " + parts.Span : null;

    /// <summary>The readout's two halves: "0.43 s" and "12:04.10–12:04.53".</summary>
    internal (string Length, string Span)? ExactRangeReadoutParts => exactRange is { } range
        ? ((range.End - range.Start).ToString("0.00", CultureInfo.InvariantCulture) + (char)0xA0 + "s", RangeTime(range.Start) + "–" + RangeTime(range.End)) : null;

    /// <summary>"12:04.10", or "1:02:04.10" past an hour: minutes, seconds and hundredths.</summary>
    internal static string RangeTime(double seconds)
    {
        var hundredths = (long)Math.Round(Math.Max(0, double.IsFinite(seconds) ? seconds : 0) * 100, MidpointRounding.AwayFromZero);
        var whole = hundredths / 100; var fraction = hundredths % 100;
        var hours = whole / 3_600; var minutes = whole / 60 % 60; var rest = whole % 60;
        return hours > 0 ? string.Create(CultureInfo.InvariantCulture, $"{hours}:{minutes:00}:{rest:00}.{fraction:00}")
            : string.Create(CultureInfo.InvariantCulture, $"{minutes}:{rest:00}.{fraction:00}");
    }

    /// <summary>What the edit bar says is selected, or how to select.</summary>
    internal string TimelineSelectionStatus
    {
        get
        {
            var words = HasSelection ? SelectionEnd - SelectionStart + 1 : 0;
            if (exactRange is not null) return words == 0 ? "Exact range" : $"Exact range, {words} {Plural(words, "word")} inside";
            if (!HasSelection) return TimelineRangeHint;
            var pauses = state?.Pauses.Count(pause => pause.AfterIndex >= SelectionStart && pause.AfterIndex < SelectionEnd) ?? 0;
            return $"{words} {Plural(words, "word")}" + (pauses == 0 ? "" : $", {pauses} {Plural(pauses, "pause")}");
        }
    }

    // MARK: Range actions (the edit bar)

    /// <summary>Whether Cut selection can run: words or pauses are selected that aren't all cut, and no exact range is set.</summary>
    internal bool TimelineCanCut => TimelineCutReason is null;

    /// <summary>Why Cut selection (Cut range while a range is set) can't run, or null: the edit bar's tooltip and help on the disabled
    /// button.</summary>
    internal string? TimelineCutReason
    {
        get
        {
            if (exactRange is not null) return TimelineCutRangeReason;
            if (!CanEditTimeline || state is not { } current) return TimelineNotReady;
            if (!HasSelection) return TimelineRangeHint;
            for (var index = SelectionStart; index <= SelectionEnd; index++) if (!current.CutWordIds.Contains(Words[index].Id)) return null;
            return current.Pauses.Any(pause => pause.AfterIndex >= SelectionStart && pause.AfterIndex < SelectionEnd && !current.CutPauseIds.Contains(pause.Id))
                ? null : TimelineAlreadyCutReason;
        }
    }

    /// <summary>Why Play range can't run, or null: nothing is selected, or nothing of the range plays in the scope's edit (all of it is
    /// cut).</summary>
    internal string? TimelinePlayRangeReason => RecordingTransportHold ?? (TimelineActionRange is not { } range ? TimelineRangeHint
        : TimelineRangePlays(range) ? null : TimelinePlayRangeCutReason);

    /// <summary>Whether any of <paramref name="range"/> (project clock) plays in the plan the preview plays the scope with. The edit bar
    /// asks on every redraw; the plan only changes with the edit state.</summary>
    private bool TimelineRangePlays(TimeRange range)
    {
        if (state is not { } current) return false;
        if (playRangeCache is { } cached && ReferenceEquals(cached.State, current) && cached.Range == range) return cached.Plays;
        bool plays;
        try { plays = TimelineRangePlayback(new RenderTimeline.Legacy(ExportRenderInput.Plan(ExportRenderInput.Media(project), current)), range) is not null; }
        catch (VoxClipException) { plays = true; }
        playRangeCache = (current, range, plays);
        return plays;
    }
    private (EditState State, TimeRange Range, bool Plays)? playRangeCache;

    /// <summary>Where Play range seeks and stops on the preview's render <paramref name="timeline"/>, both on its edited clock, from
    /// the pieces that play inside <paramref name="range"/> (project clock): from the earliest output time of any kept sample in it to
    /// the latest, each piece's share mapped within that piece. So an In cut at the head of a story part that plays first never lands on
    /// the earlier source that plays last, a stop at a part's end is that part's end, and a word selection across story parts that play
    /// out of source order plays from where it first plays on the output to where it last plays, whichever part that is. A piece that
    /// only touches the range (one sample or less), as a story part touching it in the take does, holds none of it. Null when no piece
    /// overlaps the range.</summary>
    internal static (double Start, double Stop)? TimelineRangePlayback(RenderTimeline timeline, TimeRange range)
    {
        var pieces = new TimelinePieces(timeline);
        var inside = pieces.Indices(range, TimelineAxis.Source);
        var bySource = pieces.OnAxis(TimelineAxis.Source);
        var sample = 1 / timeline.SampleRate;
        var shares = Enumerable.Range(inside.Start.Value, inside.End.Value - inside.Start.Value).Select(index => bySource[index])
            .Where(piece => Math.Min(piece.Source.End, range.End) - Math.Max(piece.Source.Start, range.Start) > sample)
            .Select(piece => (Start: Math.Clamp(timeline.MapTime(Math.Max(range.Start, piece.Source.Start)), piece.Edited.Start, piece.Edited.End),
                Stop: Math.Clamp(timeline.MapEndTime(Math.Min(range.End, piece.Source.End)), piece.Edited.Start, piece.Edited.End)))
            .Where(share => share.Stop > share.Start).ToArray();
        return shares.Length == 0 ? null : (shares.Min(share => share.Start), shares.Max(share => share.Stop));
    }

    /// <summary>Play range: from In, stopping at Out.</summary>
    internal bool PlayTimelineRange()
    {
        if (TimelinePlayRangeReason is not null || TimelineActionRange is not { } range) return false;
        EndCorrection();
        TimelineRangePlayRequested?.Invoke(this, range);
        return true;
    }

    /// <summary>Why ✦ Ask Claude can't ask about the range or words, or null.</summary>
    internal string? TimelineAskClaudeReason
    {
        get
        {
            if (OpenAskClaudeInChat is null) return "Chat isn't available here.";
            if (!HasTranscript || Busy || isLeaving) return TimelineNotReady;
            if (exactRange is not null) return AskClaudeTimeRange is null ? "Mark at least one frame to ask Claude." : null;
            return AskClaudeWordSelection is null ? TimelineRangeHint : AskClaudeWordSelectionReason;
        }
    }

    internal bool AskClaudeOnTimelineRange() =>
        TimelineAskClaudeReason is null && (exactRange is not null ? OpenAskClaudeOnTimeRange() : OpenAskClaudeOnSelection());

    /// <summary>Why Add title can't run over the range, or null.</summary>
    internal string? TimelineAddTitleReason => !CanEditTimeline ? TimelineNotReady : TimelineActionRange is null ? TimelineRangeHint : null;

    /// <summary>Add title over the range: a title named "Title" from In to Out, in the open clip, as one "Add title" step. Returns
    /// the new title's id, or null.</summary>
    internal string? AddTimelineTitleOverRange()
    {
        if (TimelineAddTitleReason is not null || TimelineActionRange is not { } range) return null;
        var bounds = ActiveClip is null ? new TimeRange(0, ProjectClockDuration) : TimelineScopeBounds((range.Start + range.End) / 2);
        var start = Math.Clamp(range.Start, bounds.Start, bounds.End);
        var end = Math.Min(Math.Min(range.End, bounds.End), ProjectClockDuration);
        if (end <= start) return Refuse("Move the playhead inside the clip to add a title.");
        var id = ClipEffects.NextId("title", project.ClipEffects.Select(effect => effect.GetProperty("id").GetString()!).ToHashSet(StringComparer.Ordinal));
        var node = new JsonObject { ["id"] = id, ["clipId"] = ActiveClip?.Id, ["kind"] = "title", ["start"] = start, ["end"] = end, ["text"] = "Title", ["position"] = "top" };
        var entry = Element(node);
        if (!ClipEffects.IsValidEntry(entry, project.Id)) return Refuse("This range can't hold a title.");
        try
        {
            if (!ReplaceProject(ClipEffects.Adding([entry], project), "Add title")) return null;
        }
        catch (VoxClipException) { return Refuse("This range can't hold a title."); }
        Announce("Title added over the range.");
        return id;
    }

    private string? Refuse(string reason)
    {
        TimelineRangeMessage = reason;
        Announce(reason);
        SelectionChanged?.Invoke(this, EventArgs.Empty);
        return null;
    }

    /// <summary>The item Trim item to range trims: of the visible titles, pictures, sounds and songs the range overlaps, the one it
    /// overlaps most (the upper lane on a tie), with its kind's name and its source span.</summary>
    internal (TimelineItemId Id, string Kind, TimeRange Span)? TimelineRangeTrimTarget
    {
        get
        {
            if (TimelineActionRange is not { } range || state is null) return null;
            // The edit bar asks on every redraw; the layout only changes with the project or the range.
            if (trimTargetCache is { } cached && ReferenceEquals(cached.Project, project) && cached.Range == range) return cached.Target;
            var target = FindTrimTarget(range);
            trimTargetCache = (project, range, target);
            return target;
        }
    }
    private (Project Project, TimeRange Range, (TimelineItemId Id, string Kind, TimeRange Span)? Target)? trimTargetCache;

    private (TimelineItemId Id, string Kind, TimeRange Span)? FindTrimTarget(TimeRange range)
    {
        var scope = project.Edits.ActiveClipId;
        TimelineItemLayout layout;
        try { layout = TimelineItems.Layout(project, RenderCallerInputs.PlacementPlan(project, scope), scope, TimelineAxis.Source); }
        catch (VoxClipException) { return null; }
        (TimelineItemId Id, string Kind, TimeRange Span, double Overlap)? best = null;
        foreach (var item in layout.Items)
        {
            if (!TimelineItemEditing.Editable(item) || item.Kind is "bleep" or "mute" || item.Id.Type is TimelineItemType.Clip or TimelineItemType.Part ||
                item.AxisIntervals.Count == 0) continue;
            var span = new TimeRange(item.AxisIntervals.Min(interval => interval.Start), item.AxisIntervals.Max(interval => interval.End));
            var overlap = Math.Min(span.End, range.End) - Math.Max(span.Start, range.Start);
            if (overlap <= 0 || overlap <= (best?.Overlap ?? 0)) continue;
            best = (item.Id, TimelineItemEditing.Name(item.Kind), span, overlap);
        }
        return best is { } found ? (found.Id, found.Kind, found.Span) : null;
    }

    /// <summary>Why Trim item to range can't run, or null.</summary>
    internal string? TimelineTrimToRangeReason
    {
        get
        {
            if (!CanEditTimeline) return TimelineNotReady;
            if (TimelineActionRange is not { } range) return TimelineRangeHint;
            if (TimelineRangeTrimTarget is not { } target) return "Put the range over a title, picture, sound or song to trim it.";
            if (range.Start <= target.Span.Start + 1e-6 && range.End >= target.Span.End - 1e-6)
                return $"The {target.Kind.ToLowerInvariant()} already fits inside the range.";
            return null;
        }
    }

    /// <summary>Trim item to range: the target's edges outside the range move to In and Out, as Ctrl+Shift+[ and ] move them to the
    /// playhead, in one "Trim to range" step.</summary>
    internal bool TrimTimelineItemToRange()
    {
        if (TimelineTrimToRangeReason is not null || TimelineActionRange is not { } range || TimelineRangeTrimTarget is not { } target) return false;
        var edits = new List<TimelineEdit>();
        if (range.Start > target.Span.Start + 1e-6) edits.Add(new TimelineEdit.Trim(target.Id, TimelineEdge.Start, range.Start));
        if (range.End < target.Span.End - 1e-6) edits.Add(new TimelineEdit.Trim(target.Id, TimelineEdge.End, range.End));
        var session = new TimelineEditSession(this, project.Edits.ActiveClipId);
        if (session.Preview(edits, "Trim to range") && session.Commit())
        {
            TimelineRangeMessage = null;
            Announce($"Trimmed the {target.Kind.ToLowerInvariant()} to the range.");
            return true;
        }
        if (session.Reason is { } reason) Refuse(reason);
        return false;
    }

    /// <summary>Why Make clip can't run, or null.</summary>
    internal string? TimelineMakeClipReason
    {
        get
        {
            if (!CanEditTimeline) return TimelineNotReady;
            if (exactRange is not null) return TimelineRangeClipWords is null ? "There are no words in this range to make a clip from." : null;
            return HasSelection ? null : TimelineRangeHint;
        }
    }

    /// <summary>The words a clip from the exact range runs between: each edge snaps to the nearest start or end of a word the range
    /// reaches into, never to a neighbour outside it. Null when no word in the scope reaches into the range (a pause or music only).</summary>
    internal (int First, int Last)? TimelineRangeClipWords => ExactRangeSource is { } range ? SnapToScopeWords(range, overlapping: true) : null;

    /// <summary>A1's word ticks between <paramref name="visibleStart"/> and <paramref name="visibleEnd"/> on the axis
    /// <paramref name="toAxis"/> maps to (issue #41): each word's start and end, the open scope's words only, and with
    /// <paramref name="skipCuts"/> (Edited) only the words that play. <paramref name="fromAxis"/>, when the axis runs in source
    /// order, limits the search to the visible words.</summary>
    internal (IReadOnlyList<double> Starts, IReadOnlyList<double> Ends) TimelineWordEdges(double visibleStart, double visibleEnd,
        Func<double, double> toAxis, Func<double, double>? fromAxis, bool skipCuts)
    {
        var starts = new List<double>(); var ends = new List<double>();
        if (!double.IsFinite(visibleStart) || !double.IsFinite(visibleEnd) || visibleEnd < visibleStart) return (starts, ends);
        var cuts = state?.CutWordIds;
        var lower = fromAxis?.Invoke(visibleStart) ?? double.NegativeInfinity;
        var upper = fromAxis?.Invoke(visibleEnd) ?? double.PositiveInfinity;
        foreach (var (first, last) in TimelineScopeSpans())
        {
            int low = first, high = last + 1;
            while (low < high) { var middle = (low + high) / 2; if (Words[middle].End < lower) low = middle + 1; else high = middle; }
            for (var index = low; index <= last && Words[index].Start <= upper; index++)
            {
                if (skipCuts && cuts?.Contains(Words[index].Id) == true) continue;
                var start = toAxis(Words[index].Start); var end = toAxis(Words[index].End);
                if (start >= visibleStart && start <= visibleEnd) starts.Add(start);
                if (end >= visibleStart && end <= visibleEnd) ends.Add(end);
            }
        }
        return (starts, ends);
    }

    /// <summary>Restores the cut a double-click hit. On Edited, <paramref name="time"/> is the drawn seam and
    /// <paramref name="tolerance"/> is half a pixel in seconds, so only that seam's own cut returns, as one "Restore cut"
    /// step. On Source, the cut word or pause under the pointer, through the same restore the timeline already used.
    /// Read-only and busy change nothing.</summary>
    internal bool RestoreTimelineCut(double time, bool edited, double tolerance)
    {
        if (IsReadOnly || Busy || state is not { } current) return false;
        var ids = edited ? SeamCutIds(current, time, tolerance) : SourceCutIds(current, time);
        if (ids.Count == 0) return false;
        if (!edited) return Apply(new EditOperation.RestoreSelection(ids));
        if (!ApplyBatch([new EditOperation.RestoreSelection(ids)], "Restore cut")) return false;
        Announcement?.Invoke(this, SummaryLine);
        return true;
    }

    /// <summary>The cut words and pauses in the take gap the seam nearest <paramref name="time"/> leaves out, within
    /// <paramref name="tolerance"/> seconds. A part boundary is not a cut.</summary>
    private List<string> SeamCutIds(EditState current, double time, double tolerance)
    {
        if (!(tolerance > 0)) return [];
        TimelinePieces pieces;
        try { pieces = new(new RenderTimeline.Legacy(TimelineLayout.Plan(this))); }
        catch (VoxClipException) { return []; }
        var gap = SeamGap(pieces, time, tolerance);
        return gap is { } range ? OverlappingCuts(current, range) : [];
    }

    /// <summary>The take time a closed cut leaves out on Edited, between the pieces either side of the seam nearest
    /// <paramref name="time"/> within <paramref name="tolerance"/> seconds.</summary>
    private static TimeRange? SeamGap(TimelinePieces pieces, double time, double tolerance)
    {
        var overlapping = pieces.Indices(new(time - tolerance, time + tolerance), TimelineAxis.Edited);
        TimeRange? nearest = null;
        var best = double.PositiveInfinity;
        for (var index = overlapping.Start.Value + 1; index < overlapping.End.Value; index++)
        {
            if (!pieces.IsSeam(index) || pieces.IsPartSeam(index)) continue;
            var before = pieces.Pieces[index - 1];
            var after = pieces.Pieces[index];
            if (before.Source.End > after.Source.Start) continue;
            var distance = Math.Abs(after.Edited.Start - time);
            if (distance > tolerance || distance >= best) continue;
            best = distance;
            nearest = new(before.Source.End, after.Source.Start);
        }
        return nearest;
    }

    /// <summary>The cut words and pauses that overlap <paramref name="gap"/> in take time, in take order.</summary>
    private static List<string> OverlappingCuts(EditState current, TimeRange gap)
    {
        var ids = new List<string>();
        var words = current.Transcript.Words;
        for (var index = FirstEndingAfter(words.Count, at => words[at].End <= gap.Start); index < words.Count && words[index].Start < gap.End; index++)
            if (current.CutWordIds.Contains(words[index].Id)) ids.Add(words[index].Id);
        var pauses = current.Pauses;
        for (var index = FirstEndingAfter(pauses.Count, at => pauses[at].End <= gap.Start); index < pauses.Count && pauses[index].Start < gap.End; index++)
            if (current.CutPauseIds.Contains(pauses[index].Id)) ids.Add(pauses[index].Id);
        return ids;
    }

    private static int FirstEndingAfter(int count, Func<int, bool> ended)
    {
        var lower = 0;
        var upper = count;
        while (lower < upper)
        {
            var middle = (lower + upper) / 2;
            if (ended(middle)) lower = middle + 1; else upper = middle;
        }
        return lower;
    }

    /// <summary>The cut word or pause under <paramref name="source"/>, as a Source double-click already restored.</summary>
    private static List<string> SourceCutIds(EditState current, double source)
    {
        var ids = new List<string>();
        foreach (var word in current.Transcript.Words)
            if (word.Start <= source && source < word.End && current.CutWordIds.Contains(word.Id)) ids.Add(word.Id);
        foreach (var pause in current.Pauses)
            if (pause.Start <= source && source < pause.End && current.CutPauseIds.Contains(pause.Id)) ids.Add(pause.Id);
        return ids;
    }
}
