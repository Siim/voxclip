#if WIN_UI_TESTS
using System.Diagnostics;
using System.Globalization;
using System.Text.RegularExpressions;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>Exact ranges, Play range and seeks in every story layout (issue #41, PR #43 round 3). Each review round found another
/// corner of the same area, so this drives the model's real entry points across all of it: stories of 2 and 3 parts in every play
/// order, parts touching in the take or separated by cut words, with every part's first or last word cut too, at 44.1 and 48 kHz,
/// with word times shifted off the 30 fps grid; on both axes, drags inside a part, across every seam both ways and past the story's
/// ends, I and O at the start, middle and end of every part and so at every seam (and where each click plays), drags shorter than a
/// frame at each part's edges, Shift-click extends with Snap off into every part from ranges inside it and at its start or end, word
/// selections across parts, and Home, End, frame steps and clicks at either end, on the preview's clock and on the plan's (right
/// after a project change). Each range must also draw in its own part on the other axis. Pure model, no UI.</summary>
public sealed class TimelineStoryMatrixTests(ITestOutputHelper output)
{
    private const double Fps = 30;
    private const double Frame = 1 / Fps;
    private static readonly Lazy<Project> Take = new(() => ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")));

    [Fact]
    public void StorySeamHasAnAccessibleJoinName()
    {
        var seam = new TimelinePartSeam(1, 21, 2, false);
        Assert.StartsWith("Join into part 2", seam.Description);
    }

    [Fact]
    public void EditingAStoryJoinUndoesOnlyThatChange()
    {
        var model = Build("BA", false, 48000, 0, EdgeCut.None).Model;
        var original = Assert.IsType<ClipRange>(model.ActiveClip).PlayParts[1];
        var dissolve = original with { Transition = JoinTransition.Dissolve };
        var withOffset = dissolve with { AudioOffsetSeconds = -.2 };
        Assert.True(model.UpdateStoryJoin(dissolve));
        Assert.True(model.UpdateStoryJoin(withOffset));
        Assert.Equal(withOffset, model.ActiveClip!.PlayParts[1]);
        model.Undo();
        Assert.Equal(dissolve, model.ActiveClip!.PlayParts[1]);
        model.Undo();
        Assert.Equal(original, model.ActiveClip!.PlayParts[1]);
    }

    [Fact]
    public void EveryRangeAndSeekGestureInEveryStoryLayoutKeepsToItsPartAndTheOutputsEnds()
    {
        var clock = Stopwatch.StartNew();
        var failures = new List<string>();
        var cases = 0;
        var stories = 0;
        string[] orders = ["AB", "BA", "ABC", "ACB", "BAC", "BCA", "CAB", "CBA"];
        foreach (var order in orders)
            foreach (var separated in new[] { false, true })
                foreach (var rate in new[] { 44100, 48000 })
                    foreach (var shift in new[] { 0, 0.01, 0.025, 0.0123457, 0.0333 })
                        foreach (var edges in new[] { EdgeCut.None, EdgeCut.Heads, EdgeCut.Tails })
                        {
                            if (edges != EdgeCut.None && shift is not (0 or 0.0123457 or 0.0333)) continue;
                            var layout = Build(order, separated, rate, shift, edges);
                            stories++;
                            foreach (var edited in new[] { true, false })
                            {
                                var probe = new Probe(layout, edited, failures);
                                probe.Run();
                                cases += probe.Cases;
                            }
                        }
        output.WriteLine($"{stories} stories, {cases} cases, {clock.Elapsed.TotalSeconds.ToString("0.00", CultureInfo.InvariantCulture)} s");
        // Failures by kind (the message with its numbers and layout blanked), each with its first case in full.
        var kinds = failures.GroupBy(failure => Regex.Replace(Regex.Replace(failure, @"^\S+ (touching|separated) ", "$1 "), @"[-+]?\d+(\.\d+)?", "#"))
            .OrderByDescending(group => group.Count()).Select(group => $"{group.Count()} × {group.Key}\n    e.g. {group.First()}");
        Assert.True(failures.Count == 0, $"{failures.Count} of {cases} cases failed:\n" + string.Join("\n", kinds.Take(30)));
    }

    private sealed record Layout(string Name, EditorViewModel Model, EditPlan Plan, RenderTimeline Timeline, TimelineStory Story, TimeRange[] Parts);

    /// <summary>Which word of every part is also cut: none, its first or its last, so the part plays less than its take and its first
    /// or last kept sample is not its edge.</summary>
    private enum EdgeCut { None, Heads, Tails }

    /// <summary>A 60-word take (0.8 s words a second apart, every word <paramref name="shift"/> s later, <paramref name="rate"/> Hz
    /// audio, 30 fps) and a story of the parts <paramref name="order"/> names in play order: A is words 20–24, B the five after and C
    /// the five after that, touching in the take; <paramref name="separated"/> leaves a cut word between them and also cuts A's first
    /// word, B's last and both of C's, so parts start and end in kept audio or in a cut. <paramref name="edges"/> also cuts every part's
    /// first or last word.</summary>
    private static Layout Build(string order, bool separated, int rate, double shift, EdgeCut edges)
    {
        var project = Take.Value;
        var stride = separated ? 6 : 5;
        int First(char id) => 20 + (id - 'A') * stride;
        var letters = order.OrderBy(id => id).ToArray();
        var words = Enumerable.Range(0, 60).Select(index => project.Transcript!.Words[0] with
        {
            Id = $"t{index}", Text = index % 10 == 9 ? "word." : "word",
            Start = index + shift, End = index + 0.8 + shift, RawStart = index + shift, RawEnd = index + 0.8 + shift
        }).ToArray();
        string[] cuts = separated
            ? [.. letters.SkipLast(1).Select(id => $"t{First(id) + 5}"), "t20", .. letters.Length > 1 ? new[] { $"t{First('B') + 4}" } : [],
                .. letters.Length > 2 ? new[] { $"t{First('C')}", $"t{First('C') + 4}" } : []]
            : [];
        cuts = [.. cuts.Concat(letters.Select(id => edges switch
        {
            EdgeCut.Heads => $"t{First(id)}", EdgeCut.Tails => $"t{First(id) + 4}", _ => null
        }).OfType<string>()).Distinct()];
        var clip = new ClipRange("clip-1", $"t{First(letters[0])}", $"t{First(letters[^1]) + 4}", null, ClipOrigin.Manual, null, null, true)
        {
            Parts = [.. order.Select(id => new ClipPart(id.ToString(), $"t{First(id)}", $"t{First(id) + 4}"))]
        };
        var source = project.Media.Source;
        var model = new EditorViewModel(project with
        {
            Media = project.Media with
            {
                Source = source with
                {
                    DurationSeconds = 60, Video = source.Video! with { FrameRate = Fps },
                    Audio = (source.Audio ?? new(rate, 2)) with { SampleRate = rate }
                }
            },
            Transcript = project.Transcript! with { Words = words, DurationSeconds = 60 },
            Edits = project.Edits with
            {
                CutWordIds = cuts, CutPauseIds = [], Corrections = new Dictionary<string, string>(), Clips = [clip], ActiveClipId = clip.Id
            },
            Ai = project.Ai with { Results = [] }
        });
        Assert.True(model.IsStoryClip);
        var plan = TimelineLayout.Plan(model);
        Assert.Equal(rate, plan.SampleRate);
        var timeline = new RenderTimeline.Legacy(plan);
        var parts = model.ClipParts.Select(part => EditingAlgorithms.ClipTimes(model.Words, part.First, part.Last)).ToArray();
        var name = $"{order} {(separated ? "separated" : "touching")} {rate} Hz +{shift.ToString(CultureInfo.InvariantCulture)} s" +
            (edges == EdgeCut.None ? "" : $", {(edges == EdgeCut.Heads ? "first" : "last")} words cut");
        return new(name, model, plan, timeline, new TimelineStory(model, plan, timeline), parts);
    }

    /// <summary>One story on one axis: runs every gesture and records each broken invariant.</summary>
    private sealed class Probe
    {
        private readonly Layout layout;
        private readonly bool edited;
        private readonly List<string> failures;
        private readonly IReadOnlyList<TimelinePartBand> bands;
        private readonly IReadOnlyList<TimelinePartBand> output;
        private readonly IReadOnlyList<TimelinePiece> pieces;
        private readonly double duration;
        private readonly double sample;
        private readonly double tolerance;
        // Where the output's first and last samples draw on the axis: past a cut at the story's head or before one at its tail on Show
        // cuts, else the axis' ends.
        private readonly double firstSound;
        private readonly double lastSound;
        internal int Cases { get; private set; }

        internal Probe(Layout layout, bool edited, List<string> failures)
        {
            this.layout = layout;
            this.edited = edited;
            this.failures = failures;
            bands = layout.Story.Bands(edited);
            output = layout.Story.Bands(true);
            pieces = new TimelinePieces(layout.Timeline).Pieces;
            duration = layout.Story.Duration(edited);
            sample = 1 / layout.Plan.SampleRate;
            // Frame rounding moves an edge up to half a frame; mapping an end from the sample before it, a sample or two more.
            tolerance = Frame / 2 + 3 * sample;
            firstSound = edited ? 0 : Math.Max(0, pieces[0].Source.Start - layout.Parts[0].Start);
            lastSound = edited ? duration : Math.Min(duration, bands[^1].Range.Start + pieces[^1].Source.End - layout.Parts[^1].Start);
            // Every part plays some of its words, in play order on both axes.
            Assert.Equal(Enumerable.Range(1, layout.Parts.Length), bands.Select(band => band.Part.Number));
            Assert.Equal(Enumerable.Range(1, layout.Parts.Length), output.Select(band => band.Part.Number));
        }

        private EditorViewModel Model => layout.Model;
        private TimelineStory Story => layout.Story;
        private string Axis => edited ? "Edited" : "Show cuts";
        private void Fail(string message) => failures.Add($"{layout.Name}, {Axis}: {message}");
        private static string Show(double time) => time.ToString("0.####", CultureInfo.InvariantCulture);
        private static string Show(TimeRange range) => $"{Show(range.Start)}–{Show(range.End)}";
        private (double Start, double End) Band(int part) => (bands[part].Range.Start, bands[part].Range.End);

        internal void Run()
        {
            var planStory = new TimelineStory(Model, layout.Plan);
            for (var part = 0; part < bands.Count; part++)
            {
                Drags(part);
                ShortDrags(part);
                Extends(part);
                InAndOut(part, Story);
                if (!edited) InAndOut(part, planStory);
            }
            Ends(Story);
            Ends(planStory);
            if (edited) WordSelections();
        }

        /// <summary>⇧-click with Snap off after a drag in the part (inside it, or out to its end) at every point the drags reach: from
        /// the edge that stays to the click on the axis, stopped at the part's edge on the click's side, wherever the part beside it
        /// lies in the take.</summary>
        private void Extends(int part)
        {
            var (start, end) = Band(part);
            // Inside the part, out to its end and back to its start: an edge at the part's start or end can sit a rounding error outside it.
            (double Anchor, double Head)[] seeds = [(start + 0.3, (start + end) / 2 + 0.0371), ((start + end) / 2 - 0.2, end), ((start + end) / 2 + 0.2, start)];
            var clicks = new List<double> { -1, duration + 1 };
            foreach (var band in bands)
                clicks.AddRange([band.Range.Start, band.Range.Start + 0.2, (band.Range.Start + band.Range.End) / 2 + 0.013, band.Range.End - 0.07, band.Range.End]);
            foreach (var (anchor, head) in seeds)
                foreach (var click in clicks)
                {
                    Cases++;
                    var name = $"⇧-click at {Show(click)} after a drag {Show(anchor)}→{Show(head)} in part {part + 1}";
                    Model.ClearExactRange();
                    if (!Model.SetExactRangeByDrag(anchor, head, Math.Max(.001, duration), Source, edited, layout.Plan.SampleRate, Story)
                        || Model.ExactRangeSource is not { } seed || Story.Span(seed, edited) is not var (lower, upper)) { Fail($"{name}: no range to extend"); continue; }
                    var at = Math.Clamp(click, 0, duration);
                    if (at < lower) lower = at;
                    else if (at > upper) upper = at;
                    else if (at - lower < upper - at) lower = at;
                    else upper = at;
                    var marked = Model.ExtendTimelineSelection(click, exact: true, Source, edited, layout.Plan.SampleRate, Story);
                    Expect(name, marked, part, Math.Clamp(lower, start, end), Math.Clamp(upper, start, end));
                }
        }

        private double Source(double time) => Story.SourceAt(time, edited);

        /// <summary>From inside the part to points in it, to its edges, into every other part and past the story's ends: the range
        /// covers the stretch from the anchor to the head, stopped at the anchor's part on the axis.</summary>
        private void Drags(int part)
        {
            var (start, end) = Band(part);
            double[] anchors = [start + 0.3, (start + end) / 2 + 0.0371, end - 0.3];
            var heads = new List<double> { -1, duration + 1 };
            foreach (var band in bands)
                heads.AddRange([band.Range.Start, band.Range.Start + 0.2, (band.Range.Start + band.Range.End) / 2 + 0.013, band.Range.End - 0.07, band.Range.End]);
            foreach (var anchor in anchors)
                foreach (var head in heads)
                    if (Math.Abs(head - anchor) > 1e-9) Drag(part, anchor, head, "drag");
        }

        /// <summary>Drags shorter than a frame at the part's start and end, inside it and across its seams: at least a frame, still in
        /// the part.</summary>
        private void ShortDrags(int part)
        {
            var (start, end) = Band(part);
            var reach = 0.4 * Frame;
            (double Anchor, double Head)[] drags =
            [
                (start, start + reach), (start + reach, start), (start + 0.1 * Frame, start + 0.6 * Frame), (start + reach, start - reach),
                (end, end - reach), (end - reach, end), (end - 0.6 * Frame, end - 0.1 * Frame), (end - reach, end + reach),
            ];
            // From the story's outer edge outward: nothing once both ends are clamped to the axis, so the range is the frame at that edge
            // of the part the band names, though the last part's end sample can start a part that plays earlier.
            if (part == 0) drags = [.. drags, (start, start - reach)];
            if (part == bands.Count - 1) drags = [.. drags, (end, end + reach)];
            foreach (var (anchor, head) in drags) Drag(part, anchor, head, "short drag");
        }

        private void Drag(int part, double anchor, double head, string kind)
        {
            Cases++;
            Model.ClearExactRange();
            var marked = Model.SetExactRangeByDrag(anchor, head, Math.Max(.001, duration), time => Story.SourceAt(time, edited), edited, layout.Plan.SampleRate, Story);
            var (start, end) = Band(part);
            double a = Math.Clamp(anchor, 0, duration), h = Math.Clamp(head, 0, duration);
            Expect($"{kind} {Show(anchor)}→{Show(head)} from part {part + 1}", marked, part,
                Math.Clamp(Math.Min(a, h), start, end), Math.Clamp(Math.Max(a, h), start, end));
        }

        /// <summary>I and O after a click at the part's start, middle and end (each seam is one part's end and the next one's start):
        /// the playhead draws where clicked (at the far right where End puts it: the output's end), and the range runs from it to the end
        /// (I) or from the start (O) of the part shown there, the one that plays next at a seam.</summary>
        private void InAndOut(int part, TimelineStory story)
        {
            var (start, end) = Band(part);
            foreach (var (label, at) in new[] { ("start", start), ("middle", (start + end) / 2 + 0.0123), ("end", end) })
                foreach (var isIn in new[] { true, false })
                {
                    Cases++;
                    var clock = story.PreviewClock is null ? " (plan's clock)" : "";
                    var name = $"{(isIn ? "I" : "O")} at part {part + 1}'s {label} ({Show(at)}){clock}";
                    Model.ClearExactRange();
                    var (shown, plays) = Click(at, story);
                    var (low, high) = at >= duration ? (lastSound, duration) : (at, at);
                    if (shown < low - 2 * sample || shown > high + 2 * sample) Fail($"{name}: the click draws the playhead at {Show(shown)}");
                    var marked = Model.SetExactRangeEdge(isIn, story.PartAt(shown, edited), edited);
                    var shows = Assert.NotNull(story.PartAt(at, edited));
                    var output = Output(at, shows);
                    if (Math.Abs(plays - output) > 2 * sample) Fail($"{name}: the click plays the output at {Show(plays)}, not {Show(output)}");
                    var (from, to) = isIn ? (shown, Band(shows).End) : (Band(shows).Start, shown);
                    // With nothing beyond the playhead on the axis, it marks nothing, or the frame or cut at the part's edge.
                    if (to - from > 1e-9 || marked) Expect(name, marked, shows, from, to, empty: to - from <= 1e-9);
                    else if (Model.ExactRangeSource is { } stray) Fail($"{name}: marks {Show(stray)} but says it marked nothing");
                }
        }

        /// <summary>A click (exact scrub) at <paramref name="at"/> on the axis, as TimelineView.SeekDisplay and Seek leave it: where
        /// the playhead draws, and where the preview plays on the output.</summary>
        private (double Shown, double Plays) Click(double at, TimelineStory story)
        {
            var seek = story.Seek(at, edited);
            Model.SourceTime = Model.ClampProjectTime(seek.Source);
            return (story.Playhead(Model.SourceTime, edited, seek.Edited, seek.ShowCutsPosition), Story.PreviewSeekTime(seek));
        }

        /// <summary>Where a click at <paramref name="at"/> in part <paramref name="part"/> (the one the playhead shows there) plays on
        /// the output: on Edited the time clicked; on Show cuts the take time there, from the next sample of the part that plays (its
        /// start in a cut first word), or the part's end on the output past its last.</summary>
        private double Output(double at, int part)
        {
            if (edited) return Math.Clamp(at, 0, layout.Timeline.Duration);
            var bounds = layout.Parts[part];
            var take = Math.Clamp(bounds.Start + at - bands[part].Range.Start, bounds.Start, bounds.End);
            var range = output[part].Range;
            foreach (var piece in pieces)
                if (piece.Edited.Start >= range.Start - sample && piece.Edited.End <= range.End + sample && take < piece.Source.End)
                    return piece.Edited.Start + Math.Max(0, take - piece.Source.Start);
            return range.End;
        }

        /// <summary>(1) inside the anchor's part and, on the axis, over the stretch <paramref name="from"/>–<paramref name="to"/>;
        /// (2) at least a frame, and a stretch shorter than a frame grows by at most a frame; (3) Play range from its first kept sample
        /// to its last on the output, inside that part's output; (4) an In or Out the stretch puts at the part's start or end on the axis
        /// is there, off the frame grid if need be; (5) on the other axis it draws inside the same part. With <paramref name="empty"/> (I or
        /// O with nothing beyond the playhead on the axis), a range wholly in a cut at the part's edge may draw nowhere on Edited, where that
        /// cut is closed.</summary>
        private void Expect(string name, bool marked, int part, double from, double to, bool empty = false)
        {
            if (!marked || Model.ExactRangeSource is not { } range) { Fail($"{name}: no range"); return; }
            var bounds = layout.Parts[part];
            if (range.Start < bounds.Start - 1e-6 || range.End > bounds.End + 1e-6)
            {
                Fail($"{name}: {Show(range)} leaves part {part + 1} ({Show(bounds)})");
                return;
            }
            if (range.End - range.Start < Frame - 1e-9) Fail($"{name}: {Show(range)} is shorter than a frame");
            var slack = to - from >= Frame ? tolerance : Frame + tolerance;
            if (Story.Span(range, edited) is not { } drawn)
            {
                if (!empty || !edited || EditorViewModel.TimelineRangePlayback(layout.Timeline, range) is not null) Fail($"{name}: {Show(range)} draws nowhere");
            }
            else if (Math.Abs(drawn.Start - from) > slack || Math.Abs(drawn.End - to) > slack)
                Fail($"{name}: {Show(range)} draws {Show(drawn.Start)}–{Show(drawn.End)}, not {Show(from)}–{Show(to)}");
            else
            {
                // An In or Out at the part's start or end on the axis stays on it, though it is off the frame grid.
                var (start, end) = Band(part);
                if (to >= end - sample && Math.Abs(drawn.End - end) > 2 * sample) Fail($"{name}: Out draws at {Show(drawn.End)}, not the part's end {Show(end)}");
                if (from <= start + sample && Math.Abs(drawn.Start - start) > 2 * sample) Fail($"{name}: In draws at {Show(drawn.Start)}, not the part's start {Show(start)}");
            }
            // The other axis draws it in the same part.
            var other = layout.Story.Bands(!edited)[part].Range;
            if (Story.Span(range, !edited) is { } across && (across.Start < other.Start - 2 * sample || across.End > other.End + 2 * sample))
                Fail($"{name}: {Show(range)} draws {Show(across.Start)}–{Show(across.End)} on {(edited ? "Show cuts" : "Edited")}, outside part {part + 1} there ({Show(other)})");
            Play(name, range, part, cut: empty || !edited);
        }

        /// <summary>Play range from the earliest output time of any kept sample in <paramref name="range"/> to the latest (pieces it
        /// reaches by a sample or less hold none of it); for an exact range, inside its part's output. Only with <paramref name="cut"/>
        /// (on Show cuts, for I or O with nothing beyond the playhead, and for words) may the range hold no kept sample, and then the
        /// edit bar says it is all cut.</summary>
        private void Play(string name, TimeRange range, int? part, bool cut = false)
        {
            var shares = pieces
                .Select(piece => (Piece: piece, Start: Math.Max(range.Start, piece.Source.Start), End: Math.Min(range.End, piece.Source.End)))
                .Where(share => share.End - share.Start > sample)
                .Select(share => (Start: share.Piece.Edited.Start + share.Start - share.Piece.Source.Start, Stop: share.Piece.Edited.Start + share.End - share.Piece.Source.Start))
                .ToArray();
            var play = EditorViewModel.TimelineRangePlayback(layout.Timeline, range);
            if (shares.Length == 0)
            {
                if (play is { } some) Fail($"{name}: {Show(range)} is all cut but plays {Show(some.Start)}–{Show(some.Stop)}");
                else if (!cut) Fail($"{name}: {Show(range)} plays nothing");
                else if (Model.TimelinePlayRangeReason != EditorViewModel.TimelinePlayRangeCutReason)
                    Fail($"{name}: {Show(range)} is all cut, but Play range says {Model.TimelinePlayRangeReason ?? "nothing"}");
                return;
            }
            if (play is not { } at) { Fail($"{name}: {Show(range)} plays nothing"); return; }
            double start = shares.Min(share => share.Start), stop = shares.Max(share => share.Stop);
            if (Math.Abs(at.Start - start) > 2 * sample || Math.Abs(at.Stop - stop) > 2 * sample)
                Fail($"{name}: {Show(range)} plays {Show(at.Start)}–{Show(at.Stop)}, not {Show(start)}–{Show(stop)}");
            if (part is { } index && (at.Start < output[index].Range.Start - 1e-6 || at.Stop > output[index].Range.End + 1e-6))
                Fail($"{name}: plays {Show(at.Start)}–{Show(at.Stop)} outside part {index + 1}'s output {Show(output[index].Range)}");
        }

        /// <summary>A word selection from the first, middle or last word of one part to one of a part later in the take.</summary>
        private void WordSelections()
        {
            var parts = Model.ClipParts.OrderBy(part => part.First).ToArray();
            for (var early = 0; early < parts.Length; early++)
                for (var late = early + 1; late < parts.Length; late++)
                    foreach (var first in new[] { parts[early].First, parts[early].First + 2, parts[early].Last })
                        foreach (var last in new[] { parts[late].First, parts[late].First + 2, parts[late].Last })
                        {
                            Cases++;
                            Model.Select(first);
                            Model.Select(last, true);
                            var name = $"words {Model.Words[first].Id}–{Model.Words[last].Id}";
                            if (Model.ExactRange is not null || Model.TimelineActionRange is not { } range) { Fail($"{name}: no word selection"); continue; }
                            Play(name, range, null, cut: true);
                        }
        }

        /// <summary>Home, End, frame steps to either end, and clicks at the far left and right (and beyond) on <paramref name="story"/>
        /// (the preview's clock, or the plan's after a project change): the preview seeks to the output's start or end, and the playhead
        /// draws in the first or last part, where that output plays.</summary>
        private void Ends(TimelineStory story)
        {
            var clock = story.PreviewClock is null ? " (plan's clock)" : "";
            var gestures = new (string Name, bool End, Func<TimelineSeek> Seek)[]
            {
                ("Home", false, () => { var (source, at) = story.Boundary(false); return new(source, at); }),
                ("End", true, () => { var (source, at) = story.Boundary(true); return new(source, at); }),
                ("a click at the far left", false, () => story.Seek(0, edited)),
                ("a click before the start", false, () => story.Seek(-Frame, edited)),
                ("a click at the far right", true, () => story.Seek(duration, edited)),
                ("a click past the end", true, () => story.Seek(duration + Frame, edited)),
                ("frame steps to the start", false, () => Step(story, -1)),
                ("frame steps to the end", true, () => Step(story, 1)),
            };
            foreach (var (name, end, seek) in gestures)
            {
                Cases++;
                var target = seek();
                var preview = Story.PreviewSeekTime(target);
                if (Math.Abs(preview - (end ? layout.Timeline.Duration : 0)) > 1e-6) Fail($"{name}{clock}: the preview seeks to {Show(preview)} of {Show(layout.Timeline.Duration)}");
                var shown = story.Playhead(Model.ClampProjectTime(target.Source), edited, target.Edited, target.ShowCutsPosition);
                // Home and End draw where the output's ends play: on Show cuts past a cut at the story's head, or before one at its tail.
                var (low, high) = name is "Home" or "End" ? (end ? (lastSound, lastSound) : (firstSound, firstSound)) : end ? (lastSound, duration) : (0, firstSound);
                if (shown < low - 2 * sample || shown > high + 2 * sample) Fail($"{name}{clock}: the playhead draws at {Show(shown)}, not {Show(low)}–{Show(high)}");
            }
        }

        /// <summary>, or . held from 2.5 frames inside the end, as TimelineView.StepPlayhead steps: the last seek.</summary>
        private TimelineSeek Step(TimelineStory story, int direction)
        {
            var from = direction > 0 ? duration - 2.5 * Frame : 2.5 * Frame;
            (double From, double To)? last = null;
            TimelineSeek? seek = null;
            for (var step = 0; step < 6; step++)
            {
                var next = Math.Clamp(TimelinePrecision.FrameStep(TimelinePrecision.StepOrigin(from, Fps, last), Fps, direction), 0, duration);
                last = (from, next);
                seek = story.Seek(next, edited);
                Model.SourceTime = Model.ClampProjectTime(seek.Source);
                from = story.Playhead(Model.SourceTime, edited, seek.Edited, seek.ShowCutsPosition);
                if (next is 0 || next >= duration) break;
            }
            return Assert.IsType<TimelineSeek>(seek);
        }

    }
}
#endif
