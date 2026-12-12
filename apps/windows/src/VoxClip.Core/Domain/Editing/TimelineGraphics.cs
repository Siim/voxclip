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

    /// <summary>Seams closer than this to the last one drawn are left out (design §5.2): a seam covers 4 epx (its coral and
    /// an edge each side), so each keeps an epx of lane beside it.</summary>
    public const double SeamSpacing = 5;

    /// <summary>A seam's coral: this many epx of the cut stroke ending at its cut, between 1 epx rules.</summary>
    public const double SeamCoral = 2;

    /// <summary>Join controls on one line of the join row keep this much lane between them.</summary>
    public const double JoinGap = 2;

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

    /// <summary>The joins the edit plays (G11): one into each kept part that directly follows the kept part before it, at
    /// where its picture starts. <paramref name="kept"/> lists the parts with something kept, in play order. A fully
    /// removed part makes no join, and neither does the splice it leaves: the planner plays that as a plain cut.</summary>
    public static IReadOnlyList<TimelineJoinGraphic> Joins(IReadOnlyList<ClipPart> parts, IReadOnlyList<(int Position, double Time)> kept)
    {
        var joins = new List<TimelineJoinGraphic>();
        for (var index = 1; index < kept.Count; index++)
        {
            var next = kept[index];
            if (next.Position == kept[index - 1].Position + 1 && next.Position < parts.Count)
                joins.Add(new(parts[next.Position], next.Position, next.Time));
        }
        return joins;
    }

    /// <summary>The closed cuts on Edited: each seam where the take does not continue, except a story part's start (a
    /// join) and a change of recording, with the take time it removed.</summary>
    public static IReadOnlyList<TimelineCutSeam> ClosedCuts(TimelinePieces pieces)
    {
        var cuts = new List<TimelineCutSeam>();
        for (var index = 0; index < pieces.Pieces.Count; index++)
            if (Cut(pieces, index) is { } cut) cuts.Add(cut);
        return cuts;
    }

    private static TimelineCutSeam? Cut(TimelinePieces pieces, int index)
    {
        if (!pieces.IsSeam(index) || pieces.IsPartSeam(index) || pieces.IsRecordingSeam(index)) return null;
        var removed = Math.Abs(pieces.Pieces[index].Source.Start - pieces.Pieces[index - 1].Source.End);
        return new(pieces.Pieces[index].Edited.Start, removed);
    }

    /// <summary>The closed cuts a lane draws and hit-tests at a zoom (G18), in time order: those whose coral, snapped to whole
    /// device pixels as it is painted (<see cref="SeamStrokes"/>), lies wholly in the lane from x 0 to <paramref name="width"/>,
    /// each at least <see cref="SeamSpacing"/> after the last one drawn. So a cut whose coral lies off the lane never hides one
    /// that shows (K3), and what shows, what Narrator reads and what a double-click restores are decided after snapping (L2).
    /// <paramref name="scale"/> and <paramref name="offset"/> are as in <see cref="DevicePixel"/>, for lane x 0. A cut left out
    /// is counted on the seam before it, which names and restores only its own cut. Only the pieces in view are read.</summary>
    public static IReadOnlyList<TimelineSeamMark> SeamMarks(TimelinePieces pieces, double origin, double pointsPerSecond, double width,
        double scale = 1, double offset = 0)
    {
        var marks = new List<TimelineSeamMark>();
        if (pointsPerSecond <= 0 || width <= 0) return marks;
        var pixel = 1 / Math.Abs(scale != 0 && double.IsFinite(scale) ? scale : 1);
        // A cut up to a device pixel past the right edge can snap onto it.
        var shown = pieces.Indices(new(origin, origin + (width + pixel) / pointsPerSecond), TimelineAxis.Edited);
        const double tolerance = 1e-9;
        for (var index = shown.Start.Value; index < shown.End.Value; index++)
        {
            if (Cut(pieces, index) is not { } cut) continue;
            var x = (cut.Time - origin) * pointsPerSecond;
            var coral = SeamStrokes(x, scale, offset).Coral;
            if (coral.Start < -tolerance || coral.End > width + tolerance) continue;
            if (marks.Count > 0 && x - marks[^1].X < SeamSpacing) marks[^1] = marks[^1] with { Hidden = marks[^1].Hidden + 1 };
            else marks.Add(new(cut, x, 0));
        }
        return marks;
    }

    /// <summary>The drawn seam a pointer at lane x <paramref name="x"/> restores: the nearest within
    /// <paramref name="reach"/>, or null.</summary>
    public static TimelineSeamMark? SeamMark(double x, IReadOnlyList<TimelineSeamMark> marks, double reach)
    {
        TimelineSeamMark? nearest = null;
        foreach (var mark in marks)
            if (Math.Abs(mark.X - x) <= reach && (nearest is not { } best || Math.Abs(mark.X - x) < Math.Abs(best.X - x))) nearest = mark;
        return nearest;
    }

    /// <summary>Removed take ranges less the gaps between recordings (G12): a guard gap holds no take, so nothing in it was
    /// cut. Both in order on the same axis.</summary>
    public static IReadOnlyList<TimeRange> Removed(IReadOnlyList<TimeRange> ranges, IReadOnlyList<TimeRange> gaps)
    {
        if (gaps.Count == 0) return ranges;
        var result = new List<TimeRange>();
        foreach (var range in ranges)
        {
            var pieces = new List<TimeRange> { range };
            foreach (var gap in gaps)
            {
                if (gap.End <= range.Start || gap.Start >= range.End) continue;
                var rest = new List<TimeRange>();
                foreach (var piece in pieces)
                {
                    if (piece.Start < gap.Start) rest.Add(new(piece.Start, Math.Min(piece.End, gap.Start)));
                    if (gap.End < piece.End) rest.Add(new(Math.Max(piece.Start, gap.End), piece.End));
                }
                pieces = rest;
            }
            result.AddRange(pieces);
        }
        return result;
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

    /// <summary>Where each join control sits in the join row (G3, K9): centred on its edit, at least
    /// <see cref="MinimumHitTarget"/> wide and inside the lane, on the first line where it clears every control already there
    /// by <see cref="JoinGap"/>. It shows the longest of its texts that fits the lane; one that clears no line with that text
    /// tries the next shorter text that fits before it takes a new line (G9). When no text fits the lane, it shows its
    /// shortest, bounded by the lane. Controls come in edit order; no two ever overlap, and none overflows a lane at least
    /// <see cref="MinimumHitTarget"/> wide.</summary>
    public static IReadOnlyList<TimelineJoinSlot> JoinRow(IReadOnlyList<TimelineJoinControl> controls, double laneWidth)
    {
        var ends = new List<double>();
        TimeRange Span(double centre, double extent)
        {
            var hit = HitSpan(centre, extent);
            var length = hit.End - hit.Start;
            var left = Math.Min(Math.Max(0, hit.Start), Math.Max(0, laneWidth - length));
            return new(left, left + length);
        }
        int Line(TimeRange span)
        {
            for (var line = 0; line < ends.Count; line++)
                if (ends[line] + JoinGap <= span.Start) return line;
            return -1;
        }
        var slots = new List<TimelineJoinSlot>(controls.Count);
        foreach (var control in controls)
        {
            IReadOnlyList<double> widths = control.Widths is { Count: > 0 } given ? given : [0];
            var fitting = new List<int>(2);
            for (var text = 0; text < widths.Count && fitting.Count < 2; text++)
                if (Math.Max(widths[text], MinimumHitTarget) <= laneWidth) fitting.Add(text);
            var bounded = fitting.Count == 0;
            if (bounded) fitting.Add(widths.Count - 1);
            TimelineJoinSlot Place(int text, int line)
            {
                var at = Span(control.Centre, bounded ? Math.Min(widths[text], laneWidth) : widths[text]);
                return new(at.Start, at.End - at.Start, line, text);
            }
            TimelineJoinSlot? fitted = null;
            foreach (var text in fitting)
            {
                var candidate = Place(text, 0);
                if (Line(new(candidate.Left, candidate.Left + candidate.Width)) is var line and >= 0) { fitted = Place(text, line); break; }
            }
            var slot = fitted ?? Place(fitting[0], ends.Count);
            if (slot.Line == ends.Count) ends.Add(slot.Left + slot.Width); else ends[slot.Line] = slot.Left + slot.Width;
            slots.Add(slot);
        }
        return slots;
    }

    /// <summary>A closed cut's seam on whole device pixels (H1, K6), in lane epx: a 1 epx rule, the <see cref="SeamCoral"/>
    /// coral ending at the cut, and a 1 epx rule. <paramref name="scale"/> is device pixels per epx and
    /// <paramref name="offset"/> the device x of lane x 0, so a fractional scale or translation counts too. Each part is a whole
    /// number of device pixels, at least one, and the coral ends on the pixel edge nearest the cut; halves round away from
    /// zero, as Swift's <c>rounded()</c> does.</summary>
    public static (TimeRange LeftRule, TimeRange Coral, TimeRange RightRule) SeamStrokes(double x, double scale, double offset)
    {
        if (scale == 0 || !double.IsFinite(scale)) scale = 1;
        var step = scale > 0 ? 1.0 : -1.0;
        var size = Math.Abs(scale);
        double Pixels(double points) => Math.Max(1, Math.Round(points * size, MidpointRounding.AwayFromZero)) * step;
        var factor = scale;
        TimeRange Span(double from, double to)
        {
            double a = (from - offset) / factor, b = (to - offset) / factor;
            return new(Math.Min(a, b), Math.Max(a, b));
        }
        var anchor = DevicePixel(x, scale, offset);
        var coral = Pixels(SeamCoral);
        var rule = Pixels(1);
        return (Span(anchor - coral - rule, anchor - coral), Span(anchor - coral, anchor), Span(anchor, anchor + rule));
    }

    /// <summary>A lane coordinate on the nearest whole device pixel, as a device coordinate (H1, K6, L3, L4).
    /// <paramref name="scale"/> is device pixels per lane epx, negative on a flipped axis, and <paramref name="offset"/> the
    /// signed device coordinate of lane 0: the whole of it, never only its fraction. Halves round away from zero, as Swift's
    /// <c>rounded()</c> does. Every seam, rule and zero line on both platforms snaps through this.</summary>
    public static double DevicePixel(double lane, double scale, double offset) =>
        Math.Round(lane * scale + offset, MidpointRounding.AwayFromZero);

    /// <summary>The zero line of a lane <paramref name="height"/> epx tall on whole device pixel rows (H1, K6): as many rows as
    /// epx scale to (at least one), on the rows nearest the middle. <paramref name="offset"/> is the device y of the lane's top
    /// edge, so a fractional translation counts. Returns its top and height in lane epx.</summary>
    public static (double Y, double Height) ZeroLine(double height, double scale, double offset)
    {
        if (scale == 0 || !double.IsFinite(scale)) scale = 1;
        var pixels = Math.Max(1, Math.Round(Math.Abs(scale), MidpointRounding.AwayFromZero));
        var low = DevicePixel(height / 2, scale, offset - pixels / 2);
        double a = (low - offset) / scale, b = (low + pixels - offset) / scale;
        return (Math.Min(a, b), pixels / Math.Abs(scale));
    }

    /// <summary>Seconds in tabular form: hundredths, with one decimal kept ("0.4 s", "0.25 s", "1.0 s").</summary>
    public static string Seconds(double value) => Seconds(value, CultureInfo.InvariantCulture);

    /// <summary>Seconds in <paramref name="culture"/>'s digits: "0.4 s", or "0,4 s" where the decimal mark is a comma.</summary>
    public static string Seconds(double value, IFormatProvider culture) => Math.Abs(value).ToString("0.0#", culture) + " s";
}

/// <summary>A closed cut's seam on Edited: where it is and how much take it removed.</summary>
public readonly record struct TimelineCutSeam(double Time, double RemovedSeconds)
{
    /// <summary>"Cut, 1.2 s removed".</summary>
    public string AccessibilityLabel => Spoken(TimelineSpeech.English);

    /// <summary>What Narrator reads, in <paramref name="speech"/>'s words.</summary>
    public string Spoken(TimelineSpeech speech) => speech.Text(TimelineSpeechKey.Seam, ("seconds", speech.Seconds(RemovedSeconds)));
}

/// <summary>A closed cut a lane draws at a zoom (G18): its cut, its lane x, and how many cuts after it were left out
/// beside it. Its identity is its cut's time, which a redraw keeps.</summary>
public readonly record struct TimelineSeamMark(TimelineCutSeam Cut, double X, int Hidden)
{
    /// <summary>"Cut, 1.2 s removed", and with cuts left out beside it "Cut, 1.2 s removed, 2 more cuts close by".</summary>
    public string AccessibilityLabel => Spoken(TimelineSpeech.English);

    /// <summary>What Narrator reads, in <paramref name="speech"/>'s words.</summary>
    public string Spoken(TimelineSpeech speech)
    {
        var seconds = speech.Seconds(Cut.RemovedSeconds);
        return Hidden switch
        {
            0 => speech.Text(TimelineSpeechKey.Seam, ("seconds", seconds)),
            1 => speech.Text(TimelineSpeechKey.SeamAndOne, ("seconds", seconds)),
            _ => speech.Text(TimelineSpeechKey.SeamAndMore, ("seconds", seconds), ("count", Hidden.ToString(CultureInfo.InvariantCulture)))
        };
    }
}

/// <summary>A join control to place in the join row: its edit's lane x and its width with each of its texts, longest first:
/// "J · 0.4 s → Part 2", "J · 0.4 s", "J".</summary>
public readonly record struct TimelineJoinControl(double Centre, IReadOnlyList<double> Widths);

/// <summary>Where a join control sits: its left edge and width in lane epx, its line (0 at the top), and which of its texts
/// it shows (an index into its control's <see cref="TimelineJoinControl.Widths"/>).</summary>
public readonly record struct TimelineJoinSlot(double Left, double Width, int Line, int Text);

/// <summary>The templates of the timeline's spoken and join-row text (G10).</summary>
public enum TimelineSpeechKey
{
    /// <summary>A dissolve's name.</summary>
    Dissolve,
    /// <summary>A dip to black's name.</summary>
    DipBlack,
    /// <summary>A dip to white's name.</summary>
    DipWhite,
    /// <summary>A push's name.</summary>
    Push,
    /// <summary>A whip's name.</summary>
    Whip,
    /// <summary>The join row's plain cut: "Cut".</summary>
    RowCut,
    /// <summary>The join row's transition: "{type} · {duration}".</summary>
    RowPicture,
    /// <summary>The join row's J offset: "J · {offset}".</summary>
    RowJ,
    /// <summary>The join row's L offset: "L · {offset}".</summary>
    RowL,
    /// <summary>A J-cut in the join row's shortest text: "J".</summary>
    RowJShort,
    /// <summary>An L-cut in the join row's shortest text: "L".</summary>
    RowLShort,
    /// <summary>The join row's transition and offset: "{picture}, {audio}".</summary>
    RowBoth,
    /// <summary>The join row's text with the incoming part: "{label} → Part {part}".</summary>
    RowInto,
    /// <summary>A plain cut join, spoken.</summary>
    SpokenCut,
    /// <summary>A transition join, spoken.</summary>
    SpokenPicture,
    /// <summary>A J-cut join, spoken.</summary>
    SpokenJ,
    /// <summary>An L-cut join, spoken.</summary>
    SpokenL,
    /// <summary>A transition with a J-cut, spoken.</summary>
    SpokenPictureJ,
    /// <summary>A transition with an L-cut, spoken.</summary>
    SpokenPictureL,
    /// <summary>A closed cut, spoken.</summary>
    Seam,
    /// <summary>A closed cut with one more left out beside it, spoken.</summary>
    SeamAndOne,
    /// <summary>A closed cut with {count} more left out beside it, spoken.</summary>
    SeamAndMore
}

/// <summary>The timeline's spoken and join-row text as whole templates (G10), so a translation can reorder every part of a
/// sentence. Placeholders are <c>{name}</c>. <see cref="English"/> gives the shared vectors' canonical text; the app fills
/// the templates from its localized strings and formats seconds in the user's culture.</summary>
public sealed record TimelineSpeech(IReadOnlyDictionary<TimelineSpeechKey, string> Templates, Func<double, string> Seconds)
{
    /// <summary>The canonical English templates.</summary>
    public static IReadOnlyDictionary<TimelineSpeechKey, string> EnglishTemplates { get; } = new Dictionary<TimelineSpeechKey, string>
    {
        [TimelineSpeechKey.Dissolve] = "Dissolve", [TimelineSpeechKey.DipBlack] = "Dip to black", [TimelineSpeechKey.DipWhite] = "Dip to white",
        [TimelineSpeechKey.Push] = "Push", [TimelineSpeechKey.Whip] = "Whip",
        [TimelineSpeechKey.RowCut] = "Cut", [TimelineSpeechKey.RowPicture] = "{type} · {duration}", [TimelineSpeechKey.RowJ] = "J · {offset}",
        [TimelineSpeechKey.RowL] = "L · {offset}", [TimelineSpeechKey.RowJShort] = "J", [TimelineSpeechKey.RowLShort] = "L", [TimelineSpeechKey.RowBoth] = "{picture}, {audio}", [TimelineSpeechKey.RowInto] = "{label} → Part {part}",
        [TimelineSpeechKey.SpokenCut] = "Cut into Part {part}", [TimelineSpeechKey.SpokenPicture] = "{type}, {duration} into Part {part}",
        [TimelineSpeechKey.SpokenJ] = "J-cut, voice leads by {offset} into Part {part}",
        [TimelineSpeechKey.SpokenL] = "L-cut, voice trails by {offset} into Part {part}",
        [TimelineSpeechKey.SpokenPictureJ] = "{type}, {duration}, J-cut, voice leads by {offset} into Part {part}",
        [TimelineSpeechKey.SpokenPictureL] = "{type}, {duration}, L-cut, voice trails by {offset} into Part {part}",
        [TimelineSpeechKey.Seam] = "Cut, {seconds} removed", [TimelineSpeechKey.SeamAndOne] = "Cut, {seconds} removed, 1 more cut close by",
        [TimelineSpeechKey.SeamAndMore] = "Cut, {seconds} removed, {count} more cuts close by"
    };

    /// <summary>The canonical English text with invariant digits, as in the shared vectors.</summary>
    public static TimelineSpeech English { get; } = new(EnglishTemplates, value => TimelineGraphics.Seconds(value));

    /// <summary>The template for <paramref name="key"/> with each <c>{name}</c> replaced; English where a template is
    /// missing.</summary>
    public string Text(TimelineSpeechKey key, params (string Name, string Value)[] values)
    {
        var text = Templates.TryGetValue(key, out var template) ? template : EnglishTemplates[key];
        foreach (var (name, value) in values) text = text.Replace("{" + name + "}", value, StringComparison.Ordinal);
        return text;
    }

    /// <summary>A part's number as it is read: 1-based ("2" for the second).</summary>
    internal static string Part(int position) => (position + 1).ToString(CultureInfo.InvariantCulture);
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

    /// <summary>The time span its marks cover on the lanes: the edit, the voice edge and the ramp.</summary>
    public TimeRange Extent
    {
        get
        {
            var lower = Math.Min(Math.Min(PictureTime, VoiceTime), Ramp?.Start ?? PictureTime);
            var upper = Math.Max(Math.Max(PictureTime, VoiceTime), Ramp?.End ?? PictureTime);
            return new(lower, upper);
        }
    }

    /// <summary>The edit, the voice edge and the ramp in lane epx at a zoom.</summary>
    public (double Picture, double Voice, TimeRange? Ramp) Xs(double origin, double pointsPerSecond)
    {
        double X(double time) => (time - origin) * pointsPerSecond;
        return (X(PictureTime), X(VoiceTime), Ramp is { } ramp ? new TimeRange(X(ramp.Start), X(ramp.End)) : null);
    }

    private TimelineSpeechKey? PictureKey => Transition switch
    {
        JoinTransition.Dissolve => TimelineSpeechKey.Dissolve,
        JoinTransition.DipBlack => TimelineSpeechKey.DipBlack,
        JoinTransition.DipWhite => TimelineSpeechKey.DipWhite,
        JoinTransition.Push => TimelineSpeechKey.Push,
        JoinTransition.Whip => TimelineSpeechKey.Whip,
        _ => null
    };

    /// <summary>The join row's text: "J · 0.4 s", "Dissolve · 0.5 s", both with a comma, or "Cut".</summary>
    public string Label => Compact(TimelineSpeech.English);

    /// <summary>The join row's text in <paramref name="speech"/>'s words.</summary>
    public string Compact(TimelineSpeech speech)
    {
        var picture = PictureKey is { } key
            ? speech.Text(TimelineSpeechKey.RowPicture, ("type", speech.Text(key)), ("duration", speech.Seconds(TransitionSeconds))) : null;
        var audio = AudioOffset == 0 ? null
            : speech.Text(AudioOffset < 0 ? TimelineSpeechKey.RowJ : TimelineSpeechKey.RowL, ("offset", speech.Seconds(AudioOffset)));
        return (picture, audio) switch
        {
            ({ } both, { } voice) => speech.Text(TimelineSpeechKey.RowBoth, ("picture", both), ("audio", voice)),
            ({ } only, null) => only,
            (null, { } only) => only,
            _ => speech.Text(TimelineSpeechKey.RowCut)
        };
    }

    /// <summary>The join row's shortest text, for a lane too narrow for the others (K9): "J" or "L" for a voice offset, else
    /// the picture transition ("Dissolve"), else "Cut". The control's glyph and spoken name still say the rest.</summary>
    public string MinimalLabel => Minimal(TimelineSpeech.English);

    /// <summary>The join row's shortest text, in <paramref name="speech"/>'s words.</summary>
    public string Minimal(TimelineSpeech speech) =>
        AudioOffset != 0 ? speech.Text(AudioOffset < 0 ? TimelineSpeechKey.RowJShort : TimelineSpeechKey.RowLShort)
        : PictureKey is { } key ? speech.Text(key) : speech.Text(TimelineSpeechKey.RowCut);

    /// <summary>The join row's text with the incoming part (G9): "J · 0.4 s → Part 2".</summary>
    public string RowLabel => Row(TimelineSpeech.English);

    /// <summary>The join row's text with the incoming part, in <paramref name="speech"/>'s words.</summary>
    public string Row(TimelineSpeech speech) =>
        speech.Text(TimelineSpeechKey.RowInto, ("label", Compact(speech)), ("part", TimelineSpeech.Part(Position)));

    /// <summary>What Narrator reads: "J-cut, voice leads by 0.4 s into Part 2".</summary>
    public string AccessibilityLabel => Spoken(TimelineSpeech.English);

    /// <summary>What Narrator reads, in <paramref name="speech"/>'s words.</summary>
    public string Spoken(TimelineSpeech speech)
    {
        var picture = PictureKey is not null;
        var key = (picture, AudioOffset < 0, AudioOffset > 0) switch
        {
            (true, true, _) => TimelineSpeechKey.SpokenPictureJ,
            (true, _, true) => TimelineSpeechKey.SpokenPictureL,
            (true, _, _) => TimelineSpeechKey.SpokenPicture,
            (false, true, _) => TimelineSpeechKey.SpokenJ,
            (false, _, true) => TimelineSpeechKey.SpokenL,
            _ => TimelineSpeechKey.SpokenCut
        };
        return speech.Text(key, ("part", TimelineSpeech.Part(Position)), ("offset", speech.Seconds(AudioOffset)),
            ("duration", speech.Seconds(TransitionSeconds)), ("type", PictureKey is { } name ? speech.Text(name) : ""));
    }
}

/// <summary>A story's joins in edit order, and how far any join's marks reach from its edit (G16, K4). Built once per story
/// and axis, so a redraw finds the joins near its view by binary search instead of reading the whole story.</summary>
public sealed class TimelineJoinIndex
{
    /// <summary>No joins.</summary>
    public static TimelineJoinIndex Empty { get; } = new([]);

    /// <summary>Sorts <paramref name="joins"/> by edit time, keeping the order of joins at the same time.</summary>
    public TimelineJoinIndex(IReadOnlyList<TimelineJoinGraphic> joins)
    {
        sorted = [.. joins.OrderBy(join => join.PictureTime)];
        foreach (var join in joins) Reach = Math.Max(Reach, Math.Max(join.PictureTime - join.Extent.Start, join.Extent.End - join.PictureTime));
    }

    /// <summary>The joins by edit time.</summary>
    public IReadOnlyList<TimelineJoinGraphic> Joins => sorted;

    private readonly TimelineJoinGraphic[] sorted;

    /// <summary>The furthest any join's voice edge or ramp reaches from its edit, in seconds.</summary>
    public double Reach { get; }

    /// <summary>The joins worth reading for <paramref name="window"/>: those with an edit within <see cref="Reach"/> of it.</summary>
    public ArraySegment<TimelineJoinGraphic> Near(TimeRange window) =>
        Slice(First(join => join.PictureTime >= window.Start - Reach), First(join => join.PictureTime > window.End + Reach));

    /// <summary>The joins with an edit in <paramref name="window"/>, in edit order.</summary>
    public ArraySegment<TimelineJoinGraphic> Edits(TimeRange window) =>
        Slice(First(join => join.PictureTime >= window.Start), First(join => join.PictureTime > window.End));

    /// <summary>The joins whose marks reach <paramref name="window"/>, in edit order.</summary>
    public List<TimelineJoinGraphic> Marks(TimeRange window)
    {
        var marks = new List<TimelineJoinGraphic>();
        foreach (var join in Near(window))
            if (join.Extent.End >= window.Start && join.Extent.Start <= window.End) marks.Add(join);
        return marks;
    }

    private ArraySegment<TimelineJoinGraphic> Slice(int start, int end) => new(sorted, start, Math.Max(0, end - start));

    /// <summary>The first position whose join (and every later one) is <paramref name="after"/>, by binary search.</summary>
    private int First(Func<TimelineJoinGraphic, bool> after)
    {
        int lower = 0, upper = sorted.Length;
        while (lower < upper)
        {
            var middle = (lower + upper) / 2;
            if (after(sorted[middle])) upper = middle; else lower = middle + 1;
        }
        return lower;
    }
}
