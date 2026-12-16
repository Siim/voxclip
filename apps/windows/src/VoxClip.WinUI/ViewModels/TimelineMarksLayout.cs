using System.Globalization;
using VoxClip.Core.Domain.Editing;

namespace VoxClip.App.ViewModels;

/// <summary>Shapes over the Parts (V1) and Voice (A1) lanes in lane epx (issue #136): each J or L join's picture and voice
/// edges, each picture transition's span, and the Source hatch spans.</summary>
/// <summary>A join control placed in the join row: its join, where it sits, the text it shows and what Narrator reads.</summary>
internal sealed record TimelineJoinPlace(TimelineJoinGraphic Join, TimelineJoinSlot Slot, string Text, string Spoken);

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

    /// <summary>The join row with <paramref name="lines"/> lines of controls (G3): each 32 epx with 1 epx between and around them.</summary>
    internal static double JoinRowHeightFor(int lines) => Math.Max(1, lines) * (TimelineGraphics.MinimumHitTarget + 1) + 1;

    /// <summary>The lanes drawn as slivers: the collapsed ones until All tracks, and an empty Words row too (G19).</summary>
    internal static IReadOnlySet<TimelineLane> Collapsed(bool allTracks, IReadOnlySet<TimelineLane> keep, bool wordsEmpty)
    {
        var collapsed = new HashSet<TimelineLane>(TimelineGraphics.CollapsedLanes(allTracks, keep));
        if (!allTracks && wordsEmpty && !keep.Contains(TimelineLane.CC)) collapsed.Add(TimelineLane.CC);
        return collapsed;
    }

    /// <summary>The joins on the axis (G11): <paramref name="bands"/> are the parts as the axis shows them, in order, each with
    /// its 1-based number and where its picture starts; <paramref name="kept"/> the numbers of the parts the edit keeps. Only a
    /// kept part that follows the kept part before it joins.</summary>
    internal static IReadOnlyList<TimelineJoinGraphic> Joins(IReadOnlyList<ClipPart>? parts, IEnumerable<(int Number, double Start)> bands, IReadOnlySet<int> kept)
    {
        if (parts is null) return [];
        var order = new List<(int Position, double Time)>();
        foreach (var (number, start) in bands)
            if (kept.Contains(number) && (order.Count == 0 || order[^1].Position != number - 1)) order.Add((number - 1, start));
        return TimelineGraphics.Joins(parts, order);
    }

    /// <summary>A join button's width for text <paramref name="text"/> epx wide: the 18 epx glyph, 4 between, 6 padding each
    /// side and its border.</summary>
    internal static double JoinButtonWidth(double text) => Math.Ceiling(text) + 18 + 4 + 12 + 2;

    /// <summary>The join controls in view (G3, G9, G16, K9): each centred on its picture edit on the first line of the join row it
    /// clears, with the longest of its texts that fits the lane ("J · 0.4 s → Part 2", "J · 0.4 s", "J"). Reads only the joins
    /// with an edit in <paramref name="window"/> (K4). <paramref name="measure"/> gives a text's width, so a control never takes
    /// its size from a button that was collapsed (G8). Returns the places and the row's lines.</summary>
    internal static (IReadOnlyList<TimelineJoinPlace> Places, int Lines) PlanJoins(TimelineJoinIndex joins, TimelineWindow window,
        double width, TimelineSpeech speech, Func<string, double> measure)
    {
        var shown = new List<(TimelineJoinGraphic Join, string[] Texts)>();
        var controls = new List<TimelineJoinControl>();
        foreach (var join in joins.Edits(new(window.Start, window.End)))
        {
            var x = window.X(join.PictureTime, width);
            if (x < 0 || x > width) continue;
            string[] texts = [join.Row(speech), join.Compact(speech), join.Minimal(speech)];
            shown.Add((join, texts));
            controls.Add(new(x, Array.ConvertAll(texts, text => JoinButtonWidth(measure(text)))));
        }
        var slots = TimelineGraphics.JoinRow(controls, width);
        var places = new List<TimelineJoinPlace>(slots.Count);
        var lines = 1;
        for (var index = 0; index < slots.Count; index++)
        {
            var (join, texts) = shown[index];
            places.Add(new(join, slots[index], texts[Math.Min(slots[index].Text, texts.Length - 1)], join.Spoken(speech)));
            lines = Math.Max(lines, slots[index].Line + 1);
        }
        return (places, lines);
    }

    /// <summary>The timeline's text in the user's number format (G10): the English templates (the Windows app has no string
    /// resources yet) with seconds in <paramref name="culture"/>'s digits.</summary>
    internal static TimelineSpeech Speech(CultureInfo culture)
    {
        if (speech is { } cached && ReferenceEquals(cached.Culture, culture)) return cached.Speech;
        var made = new TimelineSpeech(TimelineSpeech.EnglishTemplates, value => TimelineGraphics.Seconds(value, culture));
        speech = (culture, made);
        return made;
    }
    private static (CultureInfo Culture, TimelineSpeech Speech)? speech;

    /// <summary>All tracks, remembered per project in local settings, never in the project file.</summary>
    internal static string AllTracksSetting(string projectId) => $"ui.timeline.allTracks.{projectId}";

    /// <summary>The join into part <paramref name="partNumber"/> (1-based, from 2) at <paramref name="edit"/> on the axis.</summary>
    internal static TimelineJoinGraphic? Join(IReadOnlyList<ClipPart>? parts, int partNumber, double edit) =>
        parts is not null && partNumber >= 2 && partNumber <= parts.Count ? new(parts[partNumber - 1], partNumber - 1, edit) : null;

    /// <summary>The steps, ramps and hatch spans in lane epx for <paramref name="window"/> across <paramref name="width"/>.</summary>
    internal static TimelineMarks Build(TimelineJoinIndex joins, TimelineWindow window, double width, IReadOnlyList<TimelineMark> gaps)
    {
        var pointsPerSecond = width / window.Duration;
        var steps = new List<(double, double)>();
        var ramps = new List<(double, double, JoinTransition)>();
        // Only marks that reach the view (G16, K4): an edge can stay in view after its edit leaves.
        foreach (var join in joins.Marks(new(window.Start, window.End)))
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

    /// <summary>The drawn seam a double-click at track (<paramref name="x"/>, <paramref name="y"/>) restores, or null (G18, K2, L1).
    /// Only an open Parts or Voice row inside the scrolled view, and only a visible snapped mark within half the 32 epx
    /// target. A collapsed strip, the join row, a row scrolled out of view, or seams hidden while a scope change animates
    /// restores nothing. The mark names and restores only its own cut.</summary>
    internal static TimelineSeamMark? EditedSeam(double x, double y, TimelineTrackGeometry metrics, double scroll, double viewport,
        IReadOnlySet<TimelineLane> collapsed, IReadOnlyList<TimelineSeamMark> marks, bool seamsShown)
    {
        if (!seamsShown || marks.Count == 0 || !OpenPartsOrVoice(y, metrics, scroll, viewport, collapsed)) return null;
        return TimelineGraphics.SeamMark(x, marks, TimelineGraphics.MinimumHitTarget / 2);
    }

    /// <summary>Whether <paramref name="y"/> is on the open Parts or Voice row inside the scrolled view. A 10 epx sliver is closed.</summary>
    private static bool OpenPartsOrVoice(double y, TimelineTrackGeometry metrics, double scroll, double viewport, IReadOnlySet<TimelineLane> collapsed)
    {
        if (viewport > 0 && (y < scroll || y >= scroll + viewport)) return false;
        foreach (var lane in new[] { TimelineLane.V1, TimelineLane.A1 })
        {
            if (collapsed.Contains(lane) || metrics.RowHeight(lane) <= 10) continue;
            var top = metrics.Top(lane);
            if (y >= top && y < top + metrics.LaneHeight(lane)) return true;
        }
        return false;
    }

    /// <summary>Each closed cut the lanes draw (G18, L2): the tile's own <paramref name="marks"/>, keyed by the cut's time so its
    /// Narrator target survives a redraw (G17), at its lane x, with what Narrator reads ("Cut, 1.2 s removed").</summary>
    internal static IReadOnlyList<(double Key, double X, string Label)> Seams(IReadOnlyList<TimelineSeamMark> marks, TimelineSpeech? speech = null)
    {
        var seams = new List<(double, double, string)>(marks.Count);
        foreach (var mark in marks)
            seams.Add((mark.Cut.Time, mark.X, mark.Spoken(speech ?? TimelineSpeech.English)));
        return seams;
    }

    /// <summary>The selected range at its true lane x (G4, K10): the wash clipped to the lane, and a bracket only at an end in
    /// view, each with a 6 epx tick inward at the top and the bottom (at most half the range). Whether an end shows is read from
    /// its true x; its stroke then sits <paramref name="inset"/> inside it, at most half the range, so a narrow range never
    /// crosses its own brackets.</summary>
    internal static (double WashLeft, double WashRight, IReadOnlyList<(double X, double Y)[]> Brackets) Range(double left, double right, double width,
        double top, double bottom, double inset = 0)
    {
        var pad = Math.Min(inset, Math.Max(0, right - left) / 2);
        var lower = left + pad;
        var upper = right - pad;
        top += inset; bottom -= inset;
        var tick = Math.Max(0, Math.Min(6, (upper - lower) / 2));
        var brackets = new List<(double X, double Y)[]>();
        if (left >= 0 && left <= width) brackets.Add([(lower + tick, top), (lower, top), (lower, bottom), (lower + tick, bottom)]);
        if (right >= 0 && right <= width) brackets.Add([(upper - tick, top), (upper, top), (upper, bottom), (upper - tick, bottom)]);
        return (Math.Clamp(left, 0, width), Math.Clamp(right, 0, width), brackets);
    }

    /// <summary>The order of V1's and A1's layers, bottom first: V1's seams over the populated filmstrip, as on the Mac, so a cut
    /// stays visible across the picture (G7, K11).</summary>
    internal static IReadOnlyList<string> LaneLayers { get; } = ["video", "filmstrip", "videoSeams", "audio", "videoName", "story", "wordTicks"];

    /// <summary>What a join control's content is built from (G15, K11, L5): its glyph's inputs (the transition and which way the
    /// voice is offset), its text and the theme, since the glyph holds a resolved brush. A theme or contrast change, or a join whose
    /// text stays "J" while its silhouette changes, rebuilds it.</summary>
    internal static string JoinContentKey(JoinTransition transition, double audioOffset, string text, string theme) =>
        $"{transition}|{Math.Sign(audioOffset)}|{text}|{theme}";

    /// <summary>A join control's silhouette in its 18 by 12 epx glyph (issue #136): the transition's ramps, else a J or L step,
    /// else a plain cut. It depends only on what <see cref="JoinContentKey"/> keys.</summary>
    internal static IReadOnlyList<(double X, double Y)[]> JoinGlyph(JoinTransition transition, double audioOffset) =>
        transition != JoinTransition.Cut ? RampLines(1, 17, transition, -1, 14)
        : audioOffset != 0 ? StepLines(9, audioOffset < 0 ? 4 : 14, 0, 12)
        : [[(9d, 0d), (9d, 12d)]];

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
