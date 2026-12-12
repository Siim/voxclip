using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.App.ViewModels;

/// <summary>One tile of media marks in a 30-unit band. <see cref="Seams"/> are the closed cuts' 2-unit coral strokes the shared
/// rule draws (G18), <see cref="SeamEdges"/> the 1-unit rules either side of each (G14). <see cref="Baseline"/> is the zero line
/// inside each measured kept piece, so silence is flat on it, and <see cref="Capsules"/> one capsule per kept word while there
/// is no waveform (G2, design §5.2).</summary>
internal sealed record TimelineMediaTile(TimelinePieces Pieces, TimelineMark[] Video, TimelineMark[] Peaks, TimelineMark[] Core,
    TimelineMark[] GhostPeaks, TimelineMark[] GhostCore, TimelineMark[] Gaps, TimelineMark[] Seams)
{
    /// <summary>The closed cuts this tile draws, by the shared rule at its device placement (G18, L2): what Narrator reads.</summary>
    internal IReadOnlyList<TimelineSeamMark> SeamMarks { get; init; } = [];
    internal TimelineMark[] SeamEdges { get; init; } = [];
    internal TimelineMark[] Baseline { get; init; } = [];
    internal TimelineMark[] Capsules { get; init; } = [];
}

/// <summary>Where the lanes land in device pixels (H1, K6, L4): pixels per epx, the signed device x of lane x 0 and device y of
/// A1's top edge, whole (the shared rule rounds halves away from zero, so the sign and the whole position count, not only the
/// fraction), and A1's height in epx. Seams and the zero line are placed in device space from these through
/// <see cref="TimelineGraphics.DevicePixel"/>, so they fill whole pixels at any display scale. A tile is cached by the whole
/// placement, which moves only when the lane moves in the window.</summary>
internal readonly record struct TimelinePixels(double Scale, double Left, double AudioTop, double AudioHeight)
{
    /// <summary>1 pixel per epx at whole-pixel offsets, with A1 as tall as the tile's band.</summary>
    internal static TimelinePixels Logical { get; } = new(1, 0, 0, 30);

    /// <summary>The placement at <paramref name="scale"/> with the lane's origin at device (<paramref name="left"/>,
    /// <paramref name="top"/>) and A1 <paramref name="audioTop"/> epx down it.</summary>
    internal static TimelinePixels At(double scale, double left, double top, double audioTop, double audioHeight)
    {
        if (!(scale > 0)) scale = 1;
        return new(scale, left, top + audioTop * scale, audioHeight > 0 ? audioHeight : 30);
    }
}

/// <summary>Native geometry belongs to one visual. Share cached marks, but create a geometry for each path owner.</summary>
internal sealed class TimelineMediaGeometry<T>
{
    internal IReadOnlyList<T> Paths { get; }
    internal T VideoSeams { get; }
    internal T SeamEdges { get; }
    internal T VideoSeamEdges { get; }
    internal T Baseline { get; }
    internal T Capsules { get; }

    internal TimelineMediaGeometry(TimelineMediaTile tile, Func<TimelineMark[], bool, T> create)
    {
        Paths = [create(tile.Video, true), create(tile.Peaks, false), create(tile.Core, false),
            create(tile.GhostPeaks, false), create(tile.GhostCore, false), create(tile.Gaps, false),
            create(tile.Seams, false), create(tile.Video, true), create(tile.Video, true), create(tile.Video, true)];
        VideoSeams = create(tile.Seams, false);
        SeamEdges = create(tile.SeamEdges, false);
        VideoSeamEdges = create(tile.SeamEdges, false);
        Baseline = create(tile.Baseline, false);
        Capsules = create(tile.Capsules, true);
    }
}

internal sealed class TimelineTileCache
{
    internal const int Capacity = 8;
    private readonly record struct Key(EditPlan Plan, TimelineWaveform? Waveform, TimelineWindow View, double Width, bool Edited, TimelineStory? Story,
        IReadOnlyList<TimeRange>? Words, IReadOnlyList<TimeRange>? GuardGaps, TimelinePixels Pixels);
    private readonly LinkedList<(Key Key, TimelineMediaTile Tile)> entries = new();
    private EditPlan? piecePlan;
    private TimelinePieces pieces = new([]);
    internal int Count => entries.Count;
    internal int Builds { get; private set; }
    internal void Clear() { entries.Clear(); piecePlan = null; pieces = new([]); }
    /// <summary>The tile for <paramref name="window"/>. <paramref name="words"/>: the kept words in take time, drawn as capsules
    /// while there is no waveform. <paramref name="guardGaps"/>: the gaps between recordings in take time, which hold no take
    /// and so are never a removed range (G12). <paramref name="pixels"/>: where the lanes land in device pixels (K6).</summary>
    internal TimelineMediaTile Get(EditPlan plan, TimelineWaveform? waveform, TimelineWindow window, double width, bool edited, TimelineStory? story = null,
        IReadOnlyList<TimeRange>? words = null, IReadOnlyList<TimeRange>? guardGaps = null, TimelinePixels? pixels = null)
    {
        var device = pixels ?? TimelinePixels.Logical;
        var key = new Key(plan, waveform, window, width, edited, story, words, guardGaps, device);
        for (var node = entries.First; node is not null; node = node.Next)
            if (ReferenceEquals(node.Value.Key.Plan, plan) && node.Value.Key == key)
            {
                var tile = node.Value.Tile;
                entries.Remove(node); entries.AddFirst(node);
                return tile;
            }
        if (!ReferenceEquals(piecePlan, plan))
        {
            entries.Clear(); piecePlan = plan; pieces = new(new RenderTimeline.Legacy(plan));
        }
        var video = new List<TimelineMark>();
        var peaks = new List<TimelineMark>(); var core = new List<TimelineMark>();
        var ghostPeaks = new List<TimelineMark>(); var ghostCore = new List<TimelineMark>();
        var gaps = new List<TimelineMark>(); var seams = new List<TimelineMark>(); var seamEdges = new List<TimelineMark>();
        var baseline = new List<TimelineMark>(); var capsules = new List<TimelineMark>();
        var tilePieces = story is null ? pieces : edited ? story.EditedPieces : story.OpenPieces;
        var axis = edited || story is not null ? TimelineAxis.Edited : TimelineAxis.Source;
        var visible = tilePieces.Indices(new(window.Start, window.End), axis);
        // The tile's 30-unit band is scaled to A1's height, so the zero line is placed in A1's epx and then in band units.
        var zero = TimelineGraphics.ZeroLine(device.AudioHeight, device.Scale, device.AudioTop);
        var band = 30 / device.AudioHeight;
        var column = Math.Max(1, width / 2048);
        for (var index = visible.Start.Value; index < visible.End.Value; index++)
        {
            var piece = tilePieces.OnAxis(axis)[index];
            var range = piece.Range(axis);
            var left = Math.Clamp(window.X(range.Start, width), 0, width);
            var right = Math.Clamp(window.X(range.End, width), 0, width);
            if (right <= left) continue;
            video.Add(new(left, 0, right - left, 30));
            var scale = (piece.Source.End - piece.Source.Start) / (range.End - range.Start);
            // The zero line under a measured piece on whole device rows (H1, K6), so true silence is flat on it; with no waveform,
            // its kept words in view (G2, K5): the piece's visible part, mapped to take time through its speed.
            if (waveform is not null && right - left >= 3) baseline.Add(new(left + 1, zero.Y * band, right - left - 2, zero.Height * band));
            if (waveform is null && words is not null)
            {
                var shownStart = Math.Max(range.Start, window.Start);
                var shownEnd = Math.Min(range.End, window.End);
                Capsules(piece.Source, range, scale, piece.Source.Start + (shownStart - range.Start) * scale, piece.Source.Start + (shownEnd - range.Start) * scale);
            }
            Wave(left, right, piece.Source.Start - range.Start * scale, peaks, core, scale);
        }
        // Closed cuts: a 2 epx coral seam ending at the cut between 1 epx rules (issue #136, G14), only those the shared rule
        // draws (G18). Joins and recording changes draw their own.
        // Picked after snapping at the device placement (L2), so what shows is what Narrator reads.
        var seamMarks = edited ? TimelineGraphics.SeamMarks(tilePieces, window.Start, width / window.Duration, width, device.Scale, device.Left) : [];
        foreach (var mark in seamMarks)
        {
            // On whole device pixels at any scale (K6).
            var stroke = TimelineGraphics.SeamStrokes(mark.X, device.Scale, device.Left);
            seams.Add(new(stroke.Coral.Start, 0, stroke.Coral.End - stroke.Coral.Start, 30));
            seamEdges.Add(new(stroke.LeftRule.Start, 0, stroke.LeftRule.End - stroke.LeftRule.Start, 30));
            seamEdges.Add(new(stroke.RightRule.Start, 0, stroke.RightRule.End - stroke.RightRule.Start, 30));
        }
        if (!edited && story is not null)
        {
            foreach (var cut in story.OpenCuts)
            {
                var left = Math.Clamp(window.X(cut.Start, width), 0, width);
                var right = Math.Clamp(window.X(cut.End, width), 0, width);
                if (right <= left) continue;
                gaps.Add(new(left, 0, right - left, 30));
                Wave(left, right, story.SourceAt(cut.Start, false) - cut.Start, ghostPeaks, ghostCore);
            }
        }
        else if (!edited)
        {
            IReadOnlyList<MediaInterval> cuts = guardGaps is { Count: > 0 } ? Removed(plan, guardGaps) : plan.Cuts;
            var low = 0; var high = cuts.Count;
            while (low < high)
            {
                var middle = low + (high - low) / 2;
                if (cuts[middle].EndSample / plan.SampleRate <= window.Start) low = middle + 1; else high = middle;
            }
            for (var index = low; index < cuts.Count; index++)
            {
                var start = cuts[index].StartSample / plan.SampleRate;
                if (start >= window.End) break;
                var left = Math.Clamp(window.X(start, width), 0, width);
                var right = Math.Clamp(window.X(cuts[index].EndSample / plan.SampleRate, width), 0, width);
                if (right <= left) continue;
                gaps.Add(new(left, 0, right - left, 30));
                Wave(left, right, 0, ghostPeaks, ghostCore);
            }
        }
        // The words between take times shownStart and shownEnd, each drawn whole within its piece.
        void Capsules(TimeRange source, TimeRange range, double scale, double shownStart, double shownEnd)
        {
            if (words is null || shownEnd <= shownStart) return;
            var low = 0; var high = words.Count;
            while (low < high)
            {
                var middle = low + (high - low) / 2;
                if (words[middle].End <= shownStart) low = middle + 1; else high = middle;
            }
            for (var index = low; index < words.Count && words[index].Start < shownEnd; index++)
            {
                var start = Math.Max(source.Start, words[index].Start);
                var end = Math.Min(source.End, words[index].End);
                var left = window.X(range.Start + (start - source.Start) / scale, width) + 2;
                var right = window.X(range.Start + (end - source.Start) / scale, width) - 2;
                if (right - left >= 1) capsules.Add(new(left, 11, right - left, 8));
            }
        }
        void Wave(double left, double right, double offset, List<TimelineMark> peakMarks, List<TimelineMark> coreMarks, double scale = 1)
        {
            if (waveform is null) return;
            for (var horizontal = left; horizontal < right; horizontal += column)
            {
                var end = Math.Min(right, horizontal + column);
                var startTime = window.Time(horizontal, width);
                var endTime = window.Time(end, width);
                var amplitude = waveform.Query(startTime * scale + offset, endTime * scale + offset);
                if (amplitude.Peak <= 0) continue;
                var peakHeight = Math.Min(28, amplitude.Peak * Math.Sqrt(2) * 30);
                var rmsHeight = Math.Min(peakHeight, amplitude.Rms * 30);
                peakMarks.Add(new(horizontal, (30 - peakHeight) / 2, end - horizontal, peakHeight));
                coreMarks.Add(new(horizontal, (30 - rmsHeight) / 2, end - horizontal, rmsHeight));
            }
        }
        var result = new TimelineMediaTile(tilePieces, video.ToArray(), peaks.ToArray(), core.ToArray(), ghostPeaks.ToArray(), ghostCore.ToArray(), gaps.ToArray(), seams.ToArray())
        {
            SeamMarks = seamMarks, SeamEdges = seamEdges.ToArray(), Baseline = baseline.ToArray(), Capsules = capsules.ToArray()
        };
        Builds++;
        entries.AddFirst((key, result));
        if (entries.Count > Capacity) entries.RemoveLast();
        return result;
    }

    /// <summary>The plan's cuts less the gaps between recordings, on the sample grid (G12).</summary>
    private static MediaInterval[] Removed(EditPlan plan, IReadOnlyList<TimeRange> guardGaps)
    {
        var cuts = new TimeRange[plan.Cuts.Count];
        for (var index = 0; index < cuts.Length; index++) cuts[index] = new(plan.Cuts[index].StartSample / plan.SampleRate, plan.Cuts[index].EndSample / plan.SampleRate);
        var removed = TimelineGraphics.Removed(cuts, guardGaps);
        var result = new MediaInterval[removed.Count];
        for (var index = 0; index < result.Length; index++)
            result[index] = new((long)Math.Round(removed[index].Start * plan.SampleRate), (long)Math.Round(removed[index].End * plan.SampleRate));
        return result;
    }
}
