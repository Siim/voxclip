using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed record TimelinePartBand(ClipPartRow Part, TimeRange Range);
internal sealed record TimelinePartSeam(double Position, double TakeTime, int PartNumber, bool Backward, string? Recording = null, bool UsesLocalClock = false)
{
    internal const int Stroke = 3;
    internal int Width => Stroke;
    private string Time => UsesLocalClock ? EditorViewModel.RecordingTime(TakeTime) : EditorViewModel.Duration(TakeTime);
    internal string Label => Recording is { } label ? $"→ {label} {Time}" : $"{(Backward ? "↶" : "↷")} {Time}";
    internal string Description => $"Seam to part {PartNumber}, " + (Recording is { } label ? $"recording {label} at " : $"jumps {(Backward ? "back" : "ahead")} to ") +
        $"{Time}, fades over 5 ms";
}
internal sealed record RecordingOverviewRow(ProjectClock.Region Recording, double Duration, IReadOnlyList<TimelinePartBand> Parts);
internal sealed record TimelineSeek(double Source, double? Edited, double? ShowCutsPosition = null);

internal sealed class TimelineStory
{
    private readonly RenderTimeline rendering;
    private readonly TimeRange[] sources;
    private readonly TimeRange[] editedSources;
    private readonly TimelinePartBand[] open;
    private readonly TimelinePartBand[] edited;
    private readonly TimelinePartSeam[] openSeams;
    private readonly TimelinePartSeam[] editedSeams;
    internal TimelinePieces EditedPieces { get; }
    internal TimelinePieces OpenPieces { get; }
    internal IReadOnlyList<TimelinePartBand> Overview { get; }
    internal IReadOnlyList<RecordingOverviewRow> RecordingOverview { get; }
    internal IReadOnlyList<TimeRange> OpenCuts { get; }
    /// <summary>The preview's render timeline when the story's edited clock is that timeline, or null while it runs on the edit plan
    /// until the preview hands it over (after each project change); a Rewrite take can make the preview's clock differ from the plan's.
    /// Only on the preview's clock is an edited time one the preview can seek to.</summary>
    internal RenderTimeline? PreviewClock { get; }
    internal double Duration(bool closesCuts) => closesCuts ? rendering.Duration : open.LastOrDefault()?.Range.End ?? 0;
    internal IReadOnlyList<TimelinePartBand> Bands(bool closesCuts) => closesCuts ? edited : open;
    internal IReadOnlyList<TimelinePartSeam> Seams(bool closesCuts) => closesCuts ? editedSeams : openSeams;

    internal TimelineStory(EditorViewModel model, EditPlan plan, RenderTimeline? rendering = null)
    {
        var legacy = new RenderTimeline.Legacy(plan);
        this.rendering = rendering ?? legacy;
        var sample = 1 / this.rendering.SampleRate;
        PreviewClock = rendering;
        var parts = model.ClipParts;
        Overview = parts.Select(part => new TimelinePartBand(part, new(part.Start, part.End))).ToArray();
        RecordingOverview = model.HasSeveralRecordings && model.RecordingClock is { } clock ? clock.Regions.Select(region =>
            new RecordingOverviewRow(region, (double)region.DurationSamples / clock.SampleRate, parts.Where(part => part.Recording == region)
                .Select(part => new TimelinePartBand(part, new(part.Start - part.RecordingOffset, part.End - part.RecordingOffset))).ToArray())).ToArray() : [];
        sources = parts.Select((part, index) =>
        {
            var range = EditingAlgorithms.ClipTimes(model.Words, part.First, part.Last, index == 0 ? model.ActiveClip?.LeadInSeconds : null);
            return new TimeRange(range.Start, Math.Min(range.End, plan.TotalSamples / plan.SampleRate));
        }).ToArray();
        double cursor = 0;
        open = parts.Select((part, index) => new TimelinePartBand(part, new(cursor, cursor += sources[index].End - sources[index].Start))).ToArray();
        openSeams = open.Skip(1).Select((band, index) => Seam(band.Range.Start, band.Part.Start, band.Part, open[index].Part, open[index].Part.End)).ToArray();

        EditedPieces = new(this.rendering);
        var bands = new List<TimelinePartBand>();
        var renderedSources = new List<TimeRange>();
        var seams = new List<TimelinePartSeam>();
        for (var index = 0; index < EditedPieces.Pieces.Count; index++)
        {
            var piece = EditedPieces.Pieces[index];
            var section = PartIndex(piece);
            if (section < 0) continue;
            var part = parts[section];
            if (index > 0 && EditedPieces.IsPartSeam(index))
            {
                var before = EditedPieces.Pieces[index - 1];
                var previous = PartIndex(before);
                seams.Add(Seam(piece.Edited.Start, piece.Source.Start, part, previous < 0 ? part : parts[previous], before.Source.End));
            }
            if (bands.Count > 0 && bands[^1].Part.Id == part.Id)
            {
                bands[^1] = bands[^1] with { Range = new(bands[^1].Range.Start, piece.Edited.End) };
                renderedSources[^1] = new(renderedSources[^1].Start, piece.Source.End);
            }
            else
            {
                bands.Add(new(part, piece.Edited));
                renderedSources.Add(piece.Source);
            }
        }
        edited = bands.ToArray();
        editedSources = renderedSources.ToArray();
        editedSeams = seams.ToArray();
        OpenPieces = new(new TimelinePieces(legacy).Pieces.Select(piece => (Piece: piece, Section: PartIndex(piece)))
            .Where(item => item.Section >= 0).Select(item =>
            {
                var offset = open[item.Section].Range.Start - sources[item.Section].Start;
                return item.Piece with { Edited = new(item.Piece.Source.Start + offset, item.Piece.Source.End + offset) };
            }));
        var cuts = new List<TimeRange>();
        for (var index = 0; index < sources.Length; index++)
        {
            var source = sources[index];
            var offset = open[index].Range.Start - source.Start;
            foreach (var cut in plan.Cuts)
            {
                var start = Math.Max(source.Start, cut.StartSample / plan.SampleRate);
                var end = Math.Min(source.End, cut.EndSample / plan.SampleRate);
                if (start < end) cuts.Add(new(start + offset, end + offset));
            }
        }
        OpenCuts = cuts;

        // A piece is in the part its start is in, or that holds more than a sample of it: pieces start and end on samples, so the
        // piece ending a part can reach a few ulps past the part's end, into the part that touches it in the take.
        int PartIndex(TimelinePiece piece) => Array.FindIndex(sources, source =>
            source.Start - sample / 2 <= piece.Source.Start && piece.Source.Start < source.End - sample / 2 ||
            Math.Min(source.End, piece.Source.End) - Math.Max(source.Start, piece.Source.Start) > sample);
    }

    private static TimelinePartSeam Seam(double position, double source, ClipPartRow part, ClipPartRow previous, double previousEnd) =>
        new(position, source - part.RecordingOffset, part.Number, source < previousEnd,
            part.Recording != previous.Recording ? part.Recording?.Label : null, part.UsesLocalClock);

    internal double Display(double source, bool closesCuts)
    {
        if (Bands(closesCuts).Count == 0) return 0;
        var ranges = closesCuts ? editedSources : sources;
        return Display(Enumerable.Range(0, ranges.Length).MinBy(index =>
            Math.Max(ranges[index].Start - source, Math.Max(0, source - ranges[index].End))), source, closesCuts);
    }

    /// <summary>Where <paramref name="source"/> shows in the part band at <paramref name="index"/>; an <paramref name="end"/> maps
    /// from the sample before it, as the part's last sample can be the first of the part that touches it in the take.</summary>
    private double Display(int index, double source, bool closesCuts, bool end = false)
    {
        var range = (closesCuts ? editedSources : sources)[index];
        var band = Bands(closesCuts)[index];
        if (closesCuts)
            return source <= range.Start ? band.Range.Start
                : source >= range.End ? band.Range.End : Math.Clamp(end ? rendering.MapEndTime(source) : rendering.MapTime(source), band.Range.Start, band.Range.End);
        return band.Range.Start + Math.Clamp(source - range.Start, 0, range.End - range.Start);
    }

    /// <summary>Where the range <paramref name="source"/> (project clock) draws on the axis: from its share of the first part band
    /// it holds to the end of its share of the last, in play order. A part it only touches (one sample or less), as a part touching
    /// it in the take does, holds none of it. Null when it holds no part.</summary>
    internal (double Start, double End)? Span(TimeRange source, bool closesCuts)
    {
        var ranges = closesCuts ? editedSources : sources;
        var sample = 1 / rendering.SampleRate;
        var point = source.End - source.Start <= sample;
        (double Start, double End)? first = null, last = null;
        for (var index = 0; index < ranges.Length; index++)
        {
            var lower = Math.Max(source.Start, ranges[index].Start);
            var upper = Math.Min(source.End, ranges[index].End);
            if (point ? lower > upper : upper - lower <= sample) continue;
            var share = (Display(index, lower, closesCuts), Display(index, upper, closesCuts, true));
            first ??= share;
            last = share;
        }
        return first is { } head && last is { } tail ? (head.Start, Math.Max(head.Start, tail.End)) : null;
    }

    /// <summary>The story part (its index in play order) the playhead shows at <paramref name="position"/>: at a seam the part that
    /// plays next, at the end the last. Its source time alone can't say which, as a part's first sample can end the part that touches
    /// it in the take. Null without parts.</summary>
    internal int? PartAt(double position, bool closesCuts)
    {
        var bands = Bands(closesCuts);
        return bands.Count == 0 ? null : (bands.FirstOrDefault(band => position < band.Range.End) ?? bands[^1]).Part.Number - 1;
    }

    internal double SourceAt(double position, bool closesCuts)
    {
        var bands = Bands(closesCuts);
        if (bands.Count == 0) return 0;
        if (position >= Duration(closesCuts)) return closesCuts ? EditedPieces.Pieces[^1].Source.End : sources[^1].End;
        if (closesCuts) return rendering.SourceTime(position);
        var band = bands.First(item => position < item.Range.End);
        return sources[band.Part.Number - 1].Start + Math.Max(0, position - band.Range.Start);
    }

    /// <summary>An exact seek to <paramref name="position"/> on the axis (Home and End, a frame step, the slider, an exact scrub). On
    /// Edited it goes to that edited time, clamped to the story, with its source kept only as the editor's source time: a part can end
    /// on the source sample another part starts on, so mapping back through source can land in that part (the end of a story whose
    /// touching parts play in reverse would wrap to 0). Show cuts goes to the source there, with the edited time where it plays in the
    /// part shown there (where a cut there closes), so neither the preview nor the playhead lands in a part that shares that source
    /// sample or plays the source before a cut. Keep the Show cuts position on its own axis until the seek completes: it identifies
    /// the part for the playhead and can be resolved once the preview's timeline is ready. At or past the right
    /// edge on Show cuts, or on Edited off the preview's clock, the seek is End's (<see cref="Boundary"/>).</summary>
    internal TimelineSeek Seek(double position, bool closesCuts)
    {
        if (double.IsNaN(position)) position = 0;
        if (position >= Duration(closesCuts) && (!closesCuts || PreviewClock is null))
        {
            var end = Boundary(true);
            return new(end.Source, end.Edited, closesCuts ? null : Duration(false));
        }
        if (!closesCuts)
        {
            position = Math.Max(0, position);
            var source = SourceAt(position, false);
            if (PreviewClock is null) return new(source, null, position);
            var shown = PartAt(position, false) is not { } part ? -1 : Array.FindIndex(edited, band => band.Part.Number - 1 == part);
            return new(source, shown < 0 ? null : Display(shown, source, true), position);
        }
        var at = Math.Clamp(position, 0, Duration(true));
        return new(SourceAt(at, true), PreviewClock is null ? null : at);
    }

    internal double PreviewSeekTime(TimelineSeek seek)
    {
        var editedTime = seek.ShowCutsPosition is { } position ? Seek(position, false).Edited : seek.Edited;
        return editedTime is { } at ? Math.Clamp(at, 0, Duration(true)) : rendering.MapTime(seek.Source);
    }

    /// <summary>Home and End, Go to In and Go to Out: the output's own ends on either axis. The end's edited time is past every clock,
    /// so the page clamps it to the end of the one the preview plays, whichever clock the story runs on.</summary>
    internal (double Source, double Edited) Boundary(bool end) =>
        end ? (SourceAt(Duration(true), true), double.PositiveInfinity) : (SourceAt(0, true), 0);

    /// <summary>Where the playhead draws for <paramref name="source"/>: at <paramref name="edited"/> (the last exact seek's or the
    /// preview's edited time, clamped to the story) while that time still plays <paramref name="source"/>, or is where a cut holding it
    /// in the part playing there closes (a Show cuts click in a cut first word, whose source can end the part that touches it in the
    /// take), on Show cuts in that part; else where the source shows.</summary>
    internal double Playhead(double source, bool closesCuts, double? edited, double? showCutsPosition = null)
    {
        if (!closesCuts && showCutsPosition is { } position && Math.Abs(SourceAt(position, false) - source) <= 1 / rendering.SampleRate)
            return position;
        if (edited is { } value && !double.IsNaN(value) && this.edited.Length > 0)
        {
            var at = Math.Clamp(value, 0, Duration(true));
            var shown = Array.FindIndex(this.edited, band => at < band.Range.End) is var found and >= 0 ? found : this.edited.Length - 1;
            var index = this.edited[shown].Part.Number - 1;
            var sample = 1 / rendering.SampleRate;
            if (Math.Abs(SourceAt(at, true) - source) < 1e-3 ||
                sources[index].Start - sample <= source && source <= sources[index].End + sample && Math.Abs(Display(shown, source, true) - at) <= sample)
            {
                if (closesCuts) return at;
                return open[index].Range.Start + Math.Clamp(source - sources[index].Start, 0, sources[index].End - sources[index].Start);
            }
        }
        return Display(source, closesCuts);
    }

    internal IReadOnlyList<TimelineCue> OpenCaptionCues(IReadOnlyList<TimelineCaptions.Page> pages)
    {
        var cues = new List<TimelineCue>();
        foreach (var band in open)
        {
            var source = sources[band.Part.Number - 1];
            var offset = band.Range.Start - source.Start;
            var projected = pages.Where(page => page.Source.Start < source.End && page.Source.End > source.Start)
                .Select(page => page with { Source = new(Math.Max(page.Source.Start, source.Start) + offset,
                    Math.Min(page.Source.End, source.End) + offset) }).ToArray();
            cues.AddRange(TimelineCaptions.Cues(projected, TimelineAxis.Source, OpenCuts));
        }
        return cues;
    }
}
