using VoxClip.Core.Domain.Editing;

namespace VoxClip.App.ViewModels;

/// <summary>Shapes over the Parts (V1) and Voice (A1) lanes in lane epx (issue #136): each J or L join's picture and voice
/// edges, each picture transition's span, and the Source hatch spans.</summary>
internal sealed record TimelineMarks(IReadOnlyList<(double Picture, double Voice)> Steps,
    IReadOnlyList<(double Lower, double Upper, JoinTransition Transition)> Ramps, IReadOnlyList<(double Lower, double Upper)> Hatches);

/// <summary>The timeline graphics' layout on Windows (issue #136, doc/design.md §5.2), from Core's
/// <see cref="TimelineGraphics"/>: the join row, the join controls' 32 epx targets, the stepped voice edge, the ramps,
/// the closed cuts' names and the hatch stripes. The view only turns these into shapes.</summary>
internal static class TimelineMarksLayout
{
    /// <summary>The join row below A1 while a story clip has joins: a 32 epx control with 1 epx above and below.</summary>
    internal const double JoinRowHeight = TimelineGraphics.MinimumHitTarget + 2;
    /// <summary>Stripes one every 6 epx across a removed range, over a 16% fill (design §5.2, cut word range).</summary>
    internal const double HatchPeriod = 6;

    /// <summary>All tracks, remembered per project in local settings, never in the project file.</summary>
    internal static string AllTracksSetting(string projectId) => $"ui.timeline.allTracks.{projectId}";

    /// <summary>The join into part <paramref name="partNumber"/> (1-based, from 2) at <paramref name="edit"/> on the axis.</summary>
    internal static TimelineJoinGraphic? Join(IReadOnlyList<ClipPart>? parts, int partNumber, double edit) =>
        parts is not null && partNumber >= 2 && partNumber <= parts.Count ? new(parts[partNumber - 1], partNumber - 1, edit) : null;

    /// <summary>The steps, ramps and hatch spans in lane epx for <paramref name="window"/> across <paramref name="width"/>.</summary>
    internal static TimelineMarks Build(IReadOnlyList<TimelineJoinGraphic> joins, TimelineWindow window, double width, IReadOnlyList<TimelineMark> gaps)
    {
        var pointsPerSecond = width / window.Duration;
        var steps = new List<(double, double)>();
        var ramps = new List<(double, double, JoinTransition)>();
        foreach (var join in joins)
        {
            var x = join.Xs(window.Start, pointsPerSecond);
            if (join.AudioOffset != 0) steps.Add((x.Picture, x.Voice));
            if (x.Ramp is { } ramp) ramps.Add((ramp.Start, ramp.End, join.Transition));
        }
        var hatches = new List<(double, double)>();
        foreach (var gap in gaps)
            if (gap.Width >= .5) hatches.Add((gap.X, gap.X + gap.Width));
        return new(steps, ramps, hatches);
    }

    /// <summary>A join control centred on its picture edit: at least 32 epx each way, inside the lane.</summary>
    internal static (double X, double Y, double Width, double Height) JoinButton(double picture, double extent, double top, double width)
    {
        var span = TimelineGraphics.HitSpan(picture, extent);
        var length = span.End - span.Start;
        var left = Math.Clamp(span.Start, 0, Math.Max(0, width - length));
        return (left, top + 1, length, TimelineGraphics.MinimumHitTarget);
    }

    /// <summary>Each closed cut in view at its lane x, with what Narrator reads ("Cut, 1.2 s removed").</summary>
    internal static IReadOnlyList<(double X, string Label)> Seams(TimelinePieces pieces, TimelineWindow window, double width)
    {
        var seams = new List<(double, string)>();
        foreach (var cut in TimelineGraphics.ClosedCuts(pieces))
        {
            var x = window.X(cut.Time, width);
            if (x >= 0 && x <= width) seams.Add((x, cut.AccessibilityLabel));
        }
        return seams;
    }

    /// <summary>A join's stepped edge on a lane: the picture's from the top to the middle, across, and the voice's to the
    /// bottom.</summary>
    internal static IReadOnlyList<(double X, double Y)[]> StepLines(double picture, double voice, double top, double height)
    {
        var middle = top + Math.Round(height / 2);
        return [[(picture, top), (picture, middle), (voice, middle), (voice, top + height)]];
    }

    /// <summary>A transition's silhouette over its span: crossing ramps for a dissolve, a V for a dip, a slide for a push
    /// or whip.</summary>
    internal static IReadOnlyList<(double X, double Y)[]> RampLines(double lower, double upper, JoinTransition transition, double top, double height)
    {
        var high = top + 2;
        var low = top + height - 2;
        var middle = (lower + upper) / 2;
        return transition switch
        {
            JoinTransition.DipBlack or JoinTransition.DipWhite => [[(lower, high), (middle, low), (upper, high)]],
            JoinTransition.Push or JoinTransition.Whip => [[(lower, low), (middle, high)], [(middle, low), (upper, high)]],
            _ => [[(lower, high), (upper, low)], [(lower, low), (upper, high)]]
        };
    }

    /// <summary>A selected range's bracket ends over the tracks: each edge with a 6 epx tick inward at the top and the
    /// bottom (at most half the range).</summary>
    internal static IReadOnlyList<(double X, double Y)[]> Brackets(double left, double right, double top, double bottom)
    {
        var tick = Math.Min(6, (right - left) / 2);
        return [[(left + tick, top), (left, top), (left, bottom), (left + tick, bottom)],
            [(right - tick, top), (right, top), (right, bottom), (right - tick, bottom)]];
    }

    /// <summary>45° stripes across a removed span, anchored to the lane so each keeps its place as the span grows, clipped
    /// to the span.</summary>
    internal static IReadOnlyList<(double X1, double Y1, double X2, double Y2)> HatchStripes(double lower, double upper, double top, double height)
    {
        var stripes = new List<(double, double, double, double)>();
        for (var start = Math.Floor(lower / HatchPeriod) * HatchPeriod - height; start < upper; start += HatchPeriod)
        {
            // From (start, bottom) up to (start + height, top), clipped to [lower, upper].
            var left = Math.Max(lower, start);
            var right = Math.Min(upper, start + height);
            if (right <= left) continue;
            stripes.Add((left, top + height - (left - start), right, top + height - (right - start)));
        }
        return stripes;
    }
}
