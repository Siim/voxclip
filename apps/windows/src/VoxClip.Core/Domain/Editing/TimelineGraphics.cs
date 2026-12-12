using System.Globalization;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Editing;

/// <summary>The timeline's graphics, media-free (issue #136, doc/design.md §5.2), from the shared vectors in
/// shared/fixtures/timeline-graphics that the Swift <c>TimelineGraphics</c> reads too. Lanes: CC (the words), V1 (the
/// parts) and A1 (the voice) by default; All tracks brings the rest back at full height. A join steps its voice edge by
/// the audio offset and ramps a picture transition over its duration, centred on the edit. A closed cut is a seam that
/// says what it removed; a removed take range is hatched.</summary>
public static class TimelineGraphics
{
    /// <summary>The lanes at full height until All tracks: the words, the parts and the voice.</summary>
    public static IReadOnlyList<TimelineLane> DefaultLanes { get; } = [TimelineLane.CC, TimelineLane.V1, TimelineLane.A1];

    /// <summary>The smallest hit area for a join or a seam on Windows, in epx (Mac: 24 pt).</summary>
    public const double MinimumHitTarget = 32;

    /// <summary>The lanes drawn as a sliver: none with All tracks, else every lane but the defaults and <paramref name="keep"/>
    /// (a lane holding the selected item or a proposal). A sliver keeps its items and editing.</summary>
    public static IReadOnlySet<TimelineLane> CollapsedLanes(bool allTracks, IReadOnlySet<TimelineLane> keep)
    {
        var collapsed = new HashSet<TimelineLane>();
        if (allTracks) return collapsed;
        foreach (var lane in Enum.GetValues<TimelineLane>())
            if (!DefaultLanes.Contains(lane) && !keep.Contains(lane)) collapsed.Add(lane);
        return collapsed;
    }

    /// <summary>A hit span around <paramref name="centre"/>: <paramref name="extent"/> wide, never narrower than
    /// <see cref="MinimumHitTarget"/>.</summary>
    public static TimeRange HitSpan(double centre, double extent)
    {
        var half = Math.Max(extent, MinimumHitTarget) / 2;
        return new(centre - half, centre + half);
    }

    /// <summary>The closed cuts on Edited: each seam where the take does not continue, except a story part's start (a
    /// join) and a change of recording, with the take time it removed.</summary>
    public static IReadOnlyList<TimelineCutSeam> ClosedCuts(TimelinePieces pieces)
    {
        var cuts = new List<TimelineCutSeam>();
        for (var index = 0; index < pieces.Pieces.Count; index++)
        {
            if (!pieces.IsSeam(index) || pieces.IsPartSeam(index) || pieces.IsRecordingSeam(index)) continue;
            var removed = Math.Abs(pieces.Pieces[index].Source.Start - pieces.Pieces[index - 1].Source.End);
            cuts.Add(new(pieces.Pieces[index].Edited.Start, removed));
        }
        return cuts;
    }

    /// <summary>The lane spans of removed take ranges at a zoom: clipped to the lane's <paramref name="width"/>, and left
    /// out under half an epx.</summary>
    public static IReadOnlyList<TimeRange> HatchSpans(IReadOnlyList<TimeRange> removed, double origin, double pointsPerSecond, double width)
    {
        var spans = new List<TimeRange>();
        foreach (var range in removed)
        {
            var lower = Math.Max(0, (range.Start - origin) * pointsPerSecond);
            var upper = Math.Min(width, (range.End - origin) * pointsPerSecond);
            if (upper - lower >= .5) spans.Add(new(lower, upper));
        }
        return spans;
    }

    /// <summary>Seconds in tabular form: hundredths, with one decimal kept ("0.4 s", "0.25 s", "1.0 s").</summary>
    public static string Seconds(double value) => Math.Abs(value).ToString("0.0#", CultureInfo.InvariantCulture) + " s";
}

/// <summary>A closed cut's seam on Edited: where it is and how much take it removed.</summary>
public readonly record struct TimelineCutSeam(double Time, double RemovedSeconds)
{
    /// <summary>"Cut, 1.2 s removed".</summary>
    public string AccessibilityLabel => $"Cut, {TimelineGraphics.Seconds(RemovedSeconds)} removed";
}

/// <summary>One join's silhouette: the picture edit into part <see cref="Position"/> (0-based, from 1), the voice edge
/// the audio offset moves (J: earlier, L: later), and a picture transition's ramps centred on the edit.</summary>
public sealed record TimelineJoinGraphic
{
    /// <summary>Reads the join of <paramref name="part"/>, the part at <paramref name="position"/>, whose picture starts
    /// at <paramref name="time"/> on the axis.</summary>
    public TimelineJoinGraphic(ClipPart part, int position, double time)
    {
        Position = position;
        PictureTime = time;
        Transition = part.Transition ?? JoinTransition.Cut;
        TransitionSeconds = Transition == JoinTransition.Cut ? 0 : part.TransitionSeconds ?? .4;
        AudioOffset = part.AudioOffsetSeconds ?? 0;
    }

    /// <summary>The incoming part's index in play order.</summary>
    public int Position { get; }
    /// <summary>Where the picture changes parts, on the axis.</summary>
    public double PictureTime { get; }
    /// <summary>The picture transition; <see cref="JoinTransition.Cut"/> when none.</summary>
    public JoinTransition Transition { get; }
    /// <summary>The transition's length in seconds, 0 for a cut.</summary>
    public double TransitionSeconds { get; }
    /// <summary>Negative: the incoming voice starts early (J); positive: the outgoing voice runs on (L).</summary>
    public double AudioOffset { get; }
    /// <summary>Where the voice changes parts: the edit moved by the audio offset.</summary>
    public double VoiceTime => PictureTime + AudioOffset;
    /// <summary>The transition's span, centred on the edit, or null for a cut.</summary>
    public TimeRange? Ramp => Transition == JoinTransition.Cut ? null : new(PictureTime - TransitionSeconds / 2, PictureTime + TransitionSeconds / 2);

    /// <summary>The edit, the voice edge and the ramp in lane epx at a zoom.</summary>
    public (double Picture, double Voice, TimeRange? Ramp) Xs(double origin, double pointsPerSecond)
    {
        double X(double time) => (time - origin) * pointsPerSecond;
        return (X(PictureTime), X(VoiceTime), Ramp is { } ramp ? new TimeRange(X(ramp.Start), X(ramp.End)) : null);
    }

    private string? PictureName => Transition switch
    {
        JoinTransition.Dissolve => "Dissolve",
        JoinTransition.DipBlack => "Dip to black",
        JoinTransition.DipWhite => "Dip to white",
        JoinTransition.Push => "Push",
        JoinTransition.Whip => "Whip",
        _ => null
    };

    /// <summary>The join row's text: "J · 0.4 s", "Dissolve · 0.5 s", both with a comma, or "Cut".</summary>
    public string Label
    {
        get
        {
            var parts = new List<string>();
            if (PictureName is { } name) parts.Add($"{name} · {TimelineGraphics.Seconds(TransitionSeconds)}");
            if (AudioOffset != 0) parts.Add($"{(AudioOffset < 0 ? "J" : "L")} · {TimelineGraphics.Seconds(AudioOffset)}");
            return parts.Count == 0 ? "Cut" : string.Join(", ", parts);
        }
    }

    /// <summary>What Narrator reads: "J-cut, voice leads by 0.4 s into Part 2".</summary>
    public string AccessibilityLabel
    {
        get
        {
            var parts = new List<string>();
            if (PictureName is { } name) parts.Add($"{name}, {TimelineGraphics.Seconds(TransitionSeconds)}");
            if (AudioOffset < 0) parts.Add($"J-cut, voice leads by {TimelineGraphics.Seconds(AudioOffset)}");
            if (AudioOffset > 0) parts.Add($"L-cut, voice trails by {TimelineGraphics.Seconds(AudioOffset)}");
            var into = $"into Part {(Position + 1).ToString(CultureInfo.InvariantCulture)}";
            return parts.Count == 0 ? $"Cut {into}" : $"{string.Join(", ", parts)} {into}";
        }
    }
}
