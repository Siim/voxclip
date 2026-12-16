#if WIN_UI_TESTS
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>The timeline's graphics on Windows (issue #136, doc/design.md §5.2): default lanes and the join row, the
/// join controls' 32 epx targets and Narrator names, the J/L step and the ramps at a zoom, coral closed-cut seams with
/// their names, and the Source hatch over the tile's removed ranges.</summary>
public sealed class TimelineGraphicsUiTests
{
    private static readonly HashSet<TimelineLane> None = [];

    [Fact]
    public void WordsPartsAndVoiceShowUntilAllTracksAndTheJoinRowFollowsVoice()
    {
        var collapsed = TimelineGraphics.CollapsedLanes(false, None);
        var tracks = TimelineLayout.Tracks(1, null, null, collapsed, TimelineMarksLayout.JoinRowHeight);
        foreach (var lane in Enum.GetValues<TimelineLane>())
            Assert.Equal(lane is TimelineLane.CC or TimelineLane.V1 or TimelineLane.A1, tracks.RowHeight(lane) > 10);
        Assert.Equal(tracks.AudioTop + tracks.AudioHeight + 1, tracks.JoinTop);
        Assert.True(tracks.JoinHeight >= TimelineGraphics.MinimumHitTarget);
        Assert.Equal(tracks.JoinTop + tracks.JoinHeight + 1, tracks.Top(TimelineLane.S1));
        var all = TimelineLayout.Tracks(1, null, null, TimelineGraphics.CollapsedLanes(true, None));
        Assert.All(Enum.GetValues<TimelineLane>(), lane => Assert.True(all.RowHeight(lane) > 10));
        Assert.Equal(0, all.JoinHeight);
        Assert.Equal("ui.timeline.allTracks.p-1", TimelineMarksLayout.AllTracksSetting("p-1"));
    }

    [Fact]
    public void JoinControlsAreThirtyTwoEpxAndNameTheJoin()
    {
        ClipPart[] parts = [new("p1", "a", "b"), new("p2", "c", "d", AudioOffsetSeconds: -.4), new("p3", "e", "f", Transition: JoinTransition.Dissolve, TransitionSeconds: .5)];
        Assert.Null(TimelineMarksLayout.Join(parts, 1, 0));
        var join = TimelineMarksLayout.Join(parts, 2, 6)!;
        Assert.Equal("J-cut, voice leads by 0.4 s into Part 2", join.AccessibilityLabel);
        Assert.Equal("J · 0.4 s", join.Label);
        Assert.Equal("Dissolve, 0.5 s into Part 3", TimelineMarksLayout.Join(parts, 3, 9)!.AccessibilityLabel);
        var narrow = TimelineMarksLayout.JoinButton(100, 12, 200, 600);
        Assert.True(narrow.Width >= 32 && narrow.Height >= 32);
        Assert.Equal(100, narrow.X + narrow.Width / 2, 6);
        Assert.Equal(201, narrow.Y);
        var edge = TimelineMarksLayout.JoinButton(4, 80, 200, 600);
        Assert.Equal(0, edge.X);
    }

    [Fact]
    public void VoiceStepsByTheOffsetAndPicturesRampOverTheDurationAtTheZoom()
    {
        ClipPart[] parts = [new("p1", "a", "b"), new("p2", "c", "d", AudioOffsetSeconds: -.4), new("p3", "e", "f", AudioOffsetSeconds: .3),
            new("p4", "g", "h", Transition: JoinTransition.DipBlack, TransitionSeconds: .6)];
        TimelineJoinGraphic[] joins = [TimelineMarksLayout.Join(parts, 2, 6)!, TimelineMarksLayout.Join(parts, 3, 12)!, TimelineMarksLayout.Join(parts, 4, 18)!];
        var window = new TimelineWindow(0, 20);
        var marks = TimelineMarksLayout.Build(new(joins), window, 1000, []);
        Assert.Equal(2, marks.Steps.Count);
        Assert.Equal(300, marks.Steps[0].Picture, 6);
        Assert.Equal(280, marks.Steps[0].Voice, 6);
        Assert.Equal(615, marks.Steps[1].Voice, 6);
        var ramp = Assert.Single(marks.Ramps);
        Assert.Equal(30, ramp.Upper - ramp.Lower, 6);
        Assert.Equal(JoinTransition.DipBlack, ramp.Transition);
        var step = Assert.Single(TimelineMarksLayout.StepLines(300, 280, 40, 44));
        Assert.Equal([(300d, 40d), (300d, 62d), (280d, 62d), (280d, 84d)], step);
        Assert.Equal(2, TimelineMarksLayout.RampLines(100, 130, JoinTransition.Dissolve, 10, 36).Count);
        Assert.Single(TimelineMarksLayout.RampLines(100, 130, JoinTransition.DipWhite, 10, 36));
    }

    [Fact]
    public void ClosedCutsAreTwoEpxCoralSeamsThatSayWhatTheyRemoved()
    {
        var plan = new EditPlan(100, 1000, [], [new(0, 200), new(320, 500), new(625, 700)], 455, []);
        var window = new TimelineWindow(0, 5);
        var tile = new TimelineTileCache().Get(plan, null, window, 500, true);
        Assert.Equal(2, tile.Seams.Length);
        Assert.All(tile.Seams, seam => Assert.Equal(2, seam.Width));
        Assert.Equal(198, tile.Seams[0].X, 6);
        var seams = TimelineMarksLayout.Seams(tile.SeamMarks);
        Assert.Equal(["Cut, 1.2 s removed", "Cut, 1.25 s removed"], seams.Select(seam => seam.Label));
        Assert.Equal(200, seams[0].X, 6);
        Assert.Equal(380, seams[1].X, 6);
    }

    [Fact]
    public void ASelectedRangeHasBracketEndsThatTickInward()
    {
        var brackets = TimelineMarksLayout.Brackets(100, 160, 47, 200);
        Assert.Equal(2, brackets.Count);
        Assert.Equal([(106d, 47d), (100d, 47d), (100d, 200d), (106d, 200d)], brackets[0]);
        Assert.Equal([(154d, 47d), (160d, 47d), (160d, 200d), (154d, 200d)], brackets[1]);
        Assert.Equal(3, TimelineMarksLayout.Brackets(100, 106, 0, 10)[0][0].X - 100);
    }

    /// <summary>G2: a measured piece has a zero line even where it is silent, at any zoom; with no waveform each kept word is a
    /// capsule instead, and there is no zero line.</summary>
    [Fact]
    public void SilenceSitsOnAZeroLineAndNoWaveformDrawsWordCapsules()
    {
        var plan = new EditPlan(100, 1000, [new(400, 500)], [new(0, 400), new(500, 1000)], 900, []);
        var silent = TimelineWaveform.Create(Enumerable.Repeat(0f, 200).ToArray(), .05, TestContext.Current.CancellationToken);
        foreach (var width in new[] { 1000d, 60d })
        {
            var tile = new TimelineTileCache().Get(plan, silent, new TimelineWindow(0, 10), width, true);
            Assert.Empty(tile.Peaks);
            Assert.Equal(2, tile.Baseline.Length);
            Assert.All(tile.Baseline, line => Assert.True(line.Y == TimelineGraphics.ZeroLine(30, 1, 0).Y && line.Height == 1 && line.Width > 0));
            Assert.Empty(tile.Capsules);
        }
        TimeRange[] words = [new(1, 1.8), new(2, 2.8), new(6, 6.8)];
        var none = new TimelineTileCache().Get(plan, null, new TimelineWindow(0, 10), 1000, true, words: words);
        Assert.Empty(none.Baseline);
        Assert.Equal(3, none.Capsules.Length);
        Assert.Equal(102, none.Capsules[0].X, 6);
        Assert.Equal(76, none.Capsules[0].Width, 6);
        Assert.Equal(502, none.Capsules[2].X, 6);
        Assert.All(none.Capsules, capsule => Assert.True(capsule.Y == 11 && capsule.Height == 8));
        Assert.Equal(3, new TimelineTileCache().Get(plan, null, new TimelineWindow(0, 10), 120, true, words: words).Capsules.Length);
    }

    /// <summary>G18 and G14: the tile draws only the seams the shared rule keeps, each with a 1 epx rule either side.</summary>
    [Fact]
    public void DenseSeamsFollowTheSharedRuleWithAnEdgeEachSide()
    {
        var plan = new EditPlan(100, 1000, [], [new(0, 100), new(101, 102), new(103, 104), new(110, 300), new(400, 1000)], 892, []);
        var window = new TimelineWindow(0, 10);
        var tile = new TimelineTileCache().Get(plan, null, window, 100, true);
        var marks = TimelineGraphics.SeamMarks(new TimelinePieces(new RenderTimeline.Legacy(plan)), 0, 10, 100);
        Assert.Equal(marks.Count, tile.Seams.Length);
        Assert.True(marks.Count < 4);
        Assert.Equal(2 * marks.Count, tile.SeamEdges.Length);
        // Each coral on whole pixels of the default 1x placement (K6).
        Assert.Equal(marks.Select(mark => TimelineGraphics.SeamStrokes(mark.X, 1, 0).Coral.Start), tile.Seams.Select(seam => seam.X));
        Assert.Equal(marks.Select(mark => mark.Cut.Time), TimelineMarksLayout.Seams(tile.SeamMarks).Select(seam => seam.Key));
    }

    /// <summary>G12: a gap between recordings is never hatched or outlined as removed take.</summary>
    [Fact]
    public void GapsBetweenRecordingsAreNotRemovedTake()
    {
        var plan = new EditPlan(100, 1000, [new(200, 320), new(600, 700)], [new(0, 200), new(320, 600), new(700, 1000)], 780, []);
        var window = new TimelineWindow(0, 10);
        var all = new TimelineTileCache().Get(plan, null, window, 1000, false);
        Assert.Equal(2, all.Gaps.Length);
        var guarded = new TimelineTileCache().Get(plan, null, window, 1000, false, guardGaps: [new(6, 7)]);
        var gap = Assert.Single(guarded.Gaps);
        Assert.Equal(200, gap.X, 6);
        Assert.Equal(120, gap.Width, 6);
    }

    /// <summary>G11: only a kept part that follows the kept part before it joins; on Source too, where every part shows.</summary>
    [Fact]
    public void RemovedPartsMakeNoJoins()
    {
        ClipPart[] parts = [new("p1", "a", "b"), new("p2", "c", "d", AudioOffsetSeconds: -.4),
            new("p3", "e", "f", Transition: JoinTransition.Dissolve, TransitionSeconds: .5), new("p4", "g", "h", AudioOffsetSeconds: .25)];
        Assert.Equal([4], TimelineMarksLayout.Joins(parts, [(1, 0), (3, 6), (4, 9)], new HashSet<int> { 1, 3, 4 }).Select(join => join.Position + 1));
        Assert.Equal([3, 4], TimelineMarksLayout.Joins(parts, [(2, 0), (3, 4), (4, 8)], new HashSet<int> { 2, 3, 4 }).Select(join => join.Position + 1));
        var source = TimelineMarksLayout.Joins(parts, [(1, 0), (2, 5), (3, 9), (4, 14)], new HashSet<int> { 1, 2, 4 });
        Assert.Equal([2], source.Select(join => join.Position + 1));
        Assert.Equal(5, source[0].PictureTime);
    }

    /// <summary>G3, G8 and G9: close joins never overlap and keep 32 epx; each names its incoming part unless only its short
    /// text fits; a join panned back into view from either side keeps its full width.</summary>
    [Fact]
    public void CloseJoinsTakeSeparateRoomAndKeepTheirWidth()
    {
        ClipPart[] parts = [new("p1", "a", "b"), new("p2", "c", "d", AudioOffsetSeconds: -.4), new("p3", "e", "f", Transition: JoinTransition.Dissolve, TransitionSeconds: .5)];
        TimelineJoinGraphic[] joins = [new(parts[1], 1, 6), new(parts[2], 2, 6.4)];
        static double Measure(string text) => text.Length * 7;
        var speech = TimelineSpeech.English;
        var (places, lines) = TimelineMarksLayout.PlanJoins(new(joins), new TimelineWindow(0, 20), 400, speech, Measure);
        Assert.Equal(2, places.Count);
        Assert.Equal("J · 0.4 s → Part 2", places[0].Text);
        Assert.Equal("J-cut, voice leads by 0.4 s into Part 2", places[0].Spoken);
        Assert.True(lines >= 1 && places.All(place => place.Slot.Width >= TimelineGraphics.MinimumHitTarget));
        Assert.True(places[0].Slot.Line != places[1].Slot.Line || places[0].Slot.Left + places[0].Slot.Width + TimelineGraphics.JoinGap <= places[1].Slot.Left);
        Assert.Equal(lines, places.Max(place => place.Slot.Line) + 1);
        Assert.Equal(TimelineMarksLayout.JoinRowHeightFor(lines), lines * 33 + 1);
        var full = TimelineMarksLayout.JoinButtonWidth(Measure(joins[0].RowLabel));
        foreach (var start in new[] { -20d, 7d, 0d })
        {
            var (shown, _) = TimelineMarksLayout.PlanJoins(new([joins[0]]), new TimelineWindow(start, start + 20), 400, speech, Measure);
            if (start != 0) Assert.Empty(shown);
            else Assert.Equal(full, Assert.Single(shown).Slot.Width);
        }
    }

    /// <summary>G4: brackets sit at the range's true ends, so an end out of view draws none; the wash is clipped to the lane.</summary>
    [Fact]
    public void ARangeScrolledPastItsEndsDrawsNoFalseBrackets()
    {
        var both = TimelineMarksLayout.Range(-100, 700, 500, 47, 200);
        Assert.Empty(both.Brackets);
        Assert.Equal((0d, 500d), (both.WashLeft, both.WashRight));
        var one = TimelineMarksLayout.Range(120, 700, 500, 47, 200);
        Assert.Equal([(126d, 47d), (120d, 47d), (120d, 200d), (126d, 200d)], Assert.Single(one.Brackets));
        Assert.Equal(2, TimelineMarksLayout.Range(100, 160, 500, 47, 200).Brackets.Count);
    }

    /// <summary>G16: a join's marks are built only when they reach the view, by the step's and ramp's span, not the edit's.</summary>
    [Fact]
    public void MarksAreBuiltOnlyWhenTheyReachTheView()
    {
        ClipPart[] parts = [new("p1", "a", "b"), new("p2", "c", "d", AudioOffsetSeconds: 1), new("p3", "e", "f", Transition: JoinTransition.Dissolve, TransitionSeconds: .5)];
        TimelineJoinGraphic[] joins = [new(parts[1], 1, 6), new(parts[2], 2, 30)];
        var marks = TimelineMarksLayout.Build(new(joins), new TimelineWindow(6.5, 10), 350, []);
        Assert.Single(marks.Steps);
        Assert.Empty(marks.Ramps);
        Assert.Empty(TimelineMarksLayout.Build(new(joins), new TimelineWindow(7.5, 10), 250, []).Steps);
    }

    /// <summary>G19 and G10: an empty Words row is a strip until All tracks; the text follows the user's number format.</summary>
    [Fact]
    public void AnEmptyWordsRowIsAStripAndSecondsFollowTheCulture()
    {
        Assert.Contains(TimelineLane.CC, TimelineMarksLayout.Collapsed(false, None, true));
        Assert.DoesNotContain(TimelineLane.CC, TimelineMarksLayout.Collapsed(false, None, false));
        Assert.DoesNotContain(TimelineLane.CC, TimelineMarksLayout.Collapsed(true, None, true));
        var comma = (System.Globalization.CultureInfo)System.Globalization.CultureInfo.InvariantCulture.Clone();
        comma.NumberFormat.NumberDecimalSeparator = ",";
        var join = new TimelineJoinGraphic(new ClipPart("p2", "c", "d", AudioOffsetSeconds: -.4), 1, 6);
        Assert.Equal("J-cut, voice leads by 0,4 s into Part 2", join.Spoken(TimelineMarksLayout.Speech(comma)));
        Assert.Same(TimelineMarksLayout.Speech(comma), TimelineMarksLayout.Speech(comma));
    }

    [Fact]
    public void SourceHatchesTheTilesRemovedRanges()
    {
        var plan = new EditPlan(100, 1000, [new(200, 320)], [new(0, 200), new(320, 500)], 380, []);
        var tile = new TimelineTileCache().Get(plan, null, new TimelineWindow(0, 5), 500, false);
        Assert.NotEmpty(tile.Gaps);
        var marks = TimelineMarksLayout.Build(TimelineJoinIndex.Empty, new TimelineWindow(0, 5), 500, tile.Gaps);
        Assert.Equal(tile.Gaps.Select(gap => (gap.X, gap.X + gap.Width)), marks.Hatches);
        var stripes = TimelineMarksLayout.HatchStripes(100, 130, 10, 30);
        Assert.NotEmpty(stripes);
        Assert.All(stripes, stripe => Assert.True(stripe.X1 >= 100 - 1e-9 && stripe.X2 <= 130 + 1e-9));
    }

    /// <summary>K4: an unchanged 300-join story keeps its join index and its ink across redraws, and a view on one join reads and
    /// measures only that join.</summary>
    [Fact]
    public void ARedrawReusesTheStoryJoinsAndReadsOnlyTheJoinsInView()
    {
        var parts = Enumerable.Range(0, 301).Select(n => new ClipPart($"p{n}", "a", "b", AudioOffsetSeconds: -.4)).ToArray();
        var builds = 0;
        IReadOnlyList<TimelineJoinGraphic> Build()
        {
            builds++;
            return Enumerable.Range(1, 300).Select(n => new TimelineJoinGraphic(parts[n], n, n * 4.0)).ToArray();
        }
        var story = new object();
        var cache = new TimelineJoinCache();
        var index = cache.Joins(story, true, Build);
        Assert.Same(index, cache.Joins(story, true, Build));
        Assert.Equal(1, builds);
        var window = new TimelineWindow(399, 401);
        var measured = 0;
        var (places, _) = TimelineMarksLayout.PlanJoins(index, window, 500, TimelineSpeech.English, text => { measured++; return text.Length * 7.0; });
        Assert.Single(places);
        Assert.Equal(3, measured);
        Assert.Single(TimelineMarksLayout.Build(index, window, 500, []).Steps);
        Assert.True(index.Near(new(window.Start, window.End)).Count <= 3);
        Assert.True(cache.NeedsInk((window, 500.0, index, "Light")));
        Assert.False(cache.NeedsInk((window, 500.0, index, "Light")), "an unchanged redraw keeps its ink");
        Assert.True(cache.NeedsInk((new TimelineWindow(400, 402), 500.0, index, "Light")));
        Assert.NotSame(index, cache.Joins(story, false, Build));
        Assert.Equal(2, builds);
        Assert.NotSame(cache.Index, cache.Joins(new object(), false, Build));
        Assert.Equal(3, builds);
    }

    /// <summary>K5: with no waveform, a two-second view of an uncut hour builds capsules only for the words in it, the ones
    /// crossing its edges included, drawn whole.</summary>
    [Fact]
    public void MissingWaveformCapsulesAreBuiltOnlyForTheView()
    {
        var plan = new EditPlan(100, 360_000, [], [new MediaInterval(0, 360_000)], 360_000, []);
        var words = Enumerable.Range(0, 7200).Select(n => new TimeRange(n * .5 + .2, n * .5 + .6)).ToArray();
        var tile = new TimelineTileCache().Get(plan, null, new TimelineWindow(100, 102), 1000, true, words: words);
        Assert.Equal(5, tile.Capsules.Length);
        Assert.Equal(-150 + 2, tile.Capsules[0].X, 6);
        Assert.Equal(1050 - 2, tile.Capsules[^1].X + tile.Capsules[^1].Width, 6);
    }

    /// <summary>K6: at a fractional display scale and offset, the tile's seams and zero line sit on whole device pixels.</summary>
    [Theory]
    [InlineData(1.25, .3, .6)]
    [InlineData(1.5, 0, .25)]
    [InlineData(2, .5, 0)]
    public void SeamsAndTheZeroLineFillWholeDevicePixels(double scale, double left, double top)
    {
        var plan = new EditPlan(100, 1000, [new MediaInterval(400, 500)], [new MediaInterval(0, 400), new MediaInterval(500, 1000)], 900, []);
        var pixels = TimelinePixels.At(scale, left, top, 120.4, 44);
        static bool Whole(double device) => Math.Abs(device - Math.Round(device)) < 1e-6;
        var silent = TimelineWaveform.Create(Enumerable.Repeat(0f, 200).ToArray(), .05, TestContext.Current.CancellationToken);
        var tile = new TimelineTileCache().Get(plan, silent, new TimelineWindow(.13, 9.13), 900.7, true, pixels: pixels);
        Assert.NotEmpty(tile.Seams);
        foreach (var mark in tile.Seams.Concat(tile.SeamEdges))
            Assert.True(Whole(mark.X * scale + pixels.Left) && Whole((mark.X + mark.Width) * scale + pixels.Left), $"{mark} at {scale}");
        Assert.NotEmpty(tile.Baseline);
        foreach (var line in tile.Baseline)
        {
            // The band is scaled to A1's 44 epx and placed at its top.
            double Device(double band) => band * 44 / 30 * scale + pixels.AudioTop;
            Assert.True(Whole(Device(line.Y)) && Whole(Device(line.Y + line.Height)), $"{line} at {scale}");
        }
    }

    /// <summary>K9: a join whose texts are wider than the lane takes the longest that fits, and when none fits is bounded by
    /// the lane.</summary>
    [Fact]
    public void ANarrowLaneShowsTheLongestJoinTextThatFits()
    {
        var part = new ClipPart("p2", "a", "b", Transition: JoinTransition.DipBlack, TransitionSeconds: .6, AudioOffsetSeconds: -.2);
        var joins = new TimelineJoinIndex([new TimelineJoinGraphic(part, 1, 5)]);
        static double Measure(string text) => text.Length * 7.0;
        var speech = TimelineSpeech.English;
        foreach (var (width, text) in new[] { (500.0, "Dip to black · 0.6 s, J · 0.2 s → Part 2"), (300.0, "Dip to black · 0.6 s, J · 0.2 s"), (120.0, "J"), (40.0, "J") })
        {
            var (places, _) = TimelineMarksLayout.PlanJoins(joins, new TimelineWindow(0, 10), width, speech, Measure);
            var place = Assert.Single(places);
            Assert.Equal(text, place.Text);
            Assert.True(place.Slot.Left >= 0 && place.Slot.Left + place.Slot.Width <= width && place.Slot.Width >= TimelineGraphics.MinimumHitTarget, $"{width}: {place.Slot}");
        }
    }

    /// <summary>K10: whether a bracket shows is read from the range's true ends, with the production inset; a narrow range
    /// never crosses its own brackets.</summary>
    [Fact]
    public void BracketInsetsNeverMakeAFalseEnd()
    {
        Assert.Single(TimelineMarksLayout.Range(-.5, 100, 400, 0, 50, .75).Brackets);
        Assert.Single(TimelineMarksLayout.Range(300, 400.5, 400, 0, 50, .75).Brackets);
        Assert.Empty(TimelineMarksLayout.Range(-1000, 5000, 400, 0, 50, .75).Brackets);
        var narrow = TimelineMarksLayout.Range(10, 11.2, 400, 0, 50, .75).Brackets;
        Assert.Equal(2, narrow.Count);
        Assert.True(narrow[0][1].X <= narrow[1][1].X && narrow[0][0].X >= narrow[0][1].X && narrow[1][0].X <= narrow[1][1].X);
    }

    /// <summary>K11: V1's seams lie over the populated filmstrip, which lies over the video pieces.</summary>
    [Fact]
    public void SeamsStackOverThePicture()
    {
        var layers = TimelineMarksLayout.LaneLayers.ToList();
        Assert.True(layers.IndexOf("video") >= 0 && layers.IndexOf("filmstrip") > layers.IndexOf("video"));
        Assert.True(layers.IndexOf("videoSeams") > layers.IndexOf("filmstrip"));
    }

    /// <summary>K11: a join control's content is rebuilt when the theme or contrast scheme changes, and only then.</summary>
    [Fact]
    public void AJoinsContentFollowsTheTheme()
    {
        static string Key(string theme) => TimelineMarksLayout.JoinContentKey(JoinTransition.Cut, -.4, "J · 0.4 s", theme);
        Assert.NotEqual(Key("Light"), Key("Dark"));
        Assert.NotEqual(Key("Dark"), Key("HighContrast:Aquatic"));
        Assert.Equal(Key("Dark"), Key("Dark"));
    }

    /// <summary>K11: a seam's Narrator target is the same object on every redraw while its cut stays in view.</summary>
    [Fact]
    public void SeamTargetsSurviveRedraws()
    {
        var plan = new EditPlan(100, 1000, [new MediaInterval(200, 210), new MediaInterval(400, 410)], [new MediaInterval(0, 200), new MediaInterval(210, 400), new MediaInterval(410, 1000)], 980, []);
        var pieces = new TimelinePieces(new RenderTimeline.Legacy(plan));
        var targets = new TimelineKeyedTargets<double, object>();
        var removed = new List<object>();
        void Redraw(TimelineWindow window) =>
            targets.Update(TimelineMarksLayout.Seams(TimelineGraphics.SeamMarks(pieces, window.Start, 500 / window.Duration, 500))
                .Select(seam => seam.Key).ToHashSet(), _ => new object(), removed.Add);
        Redraw(new(0, 5));
        Assert.Equal(2, targets.Targets.Count);
        var key = targets.Targets.Keys.Max();
        var second = targets.Targets[key];
        Redraw(new(0, 5));
        Assert.Same(second, targets.Targets[key]);
        Redraw(new(2.5, 7.5));
        Assert.Same(second, targets.Targets[key]);
        Assert.Single(targets.Targets);
        Assert.Single(removed);
    }
    /// <summary>L4: a lane origin left of device 0 keeps its sign: the tile's seam and zero line land where the shared
    /// device-pixel rule puts them, halves away from zero, never where the origin's fraction alone would.</summary>
    [Fact]
    public void ANegativeOriginSnapsAsTheSharedRuleDoes()
    {
        var plan = new EditPlan(100, 1000, [new MediaInterval(100, 200)], [new MediaInterval(0, 100), new MediaInterval(200, 1000)], 900, []);
        var silent = TimelineWaveform.Create(Enumerable.Repeat(0f, 200).ToArray(), .05, TestContext.Current.CancellationToken);
        // Lane x 0 at device -20; A1's top at device -43 + 10 x 1.25 = -30.5.
        var tile = new TimelineTileCache().Get(plan, silent, new TimelineWindow(0, 10), 100, true, pixels: TimelinePixels.At(1.25, -20, -43, 10, 44));
        var coral = Assert.Single(tile.Seams);
        Assert.Equal(TimelineGraphics.DevicePixel(10, 1.25, -20), (coral.X + coral.Width) * 1.25 - 20, 6);
        var line = tile.Baseline[0];
        Assert.Equal(TimelineGraphics.DevicePixel(22, 1.25, -30.5 - .5), line.Y * 44 / 30 * 1.25 - 30.5, 6);
    }

    /// <summary>L2: which seams show is decided after snapping. At 1.25x with lane x 0 at device 0.75, a cut whose coral snaps
    /// past the lane's left edge is not drawn and hides nothing, and Narrator reads the tile's own seams.</summary>
    [Fact]
    public void SeamsShowByTheirSnappedCoral()
    {
        var plan = new EditPlan(100, 120, [new MediaInterval(50, 60), new MediaInterval(63, 70)],
            [new MediaInterval(0, 50), new MediaInterval(60, 63), new MediaInterval(70, 120)], 103, []);
        var tile = new TimelineTileCache().Get(plan, null, new TimelineWindow(.479, 1.479), 100, true, pixels: TimelinePixels.At(1.25, .75, 0, 0, 44));
        var coral = Assert.Single(tile.Seams);
        Assert.Equal(TimelineGraphics.DevicePixel(5.1, 1.25, .75), (coral.X + coral.Width) * 1.25 + .75, 6);
        Assert.Equal([.53], TimelineMarksLayout.Seams(tile.SeamMarks).Select(seam => Math.Round(seam.Key, 6)));
    }

    /// <summary>L5: two joins with the same shortest text and theme but different silhouettes get different content, so a dip
    /// edited into a dissolve redraws its glyph; the same silhouette keeps its content.</summary>
    [Fact]
    public void AJoinsContentFollowsItsSilhouette()
    {
        TimelineJoinGraphic Join(JoinTransition transition, double offset) =>
            new(new ClipPart("p2", "a", "b", AudioOffsetSeconds: offset, Transition: transition, TransitionSeconds: .5), 1, 4);
        var dip = Join(JoinTransition.DipBlack, -.4);
        var dissolve = Join(JoinTransition.Dissolve, -.4);
        Assert.Equal(dip.MinimalLabel, dissolve.MinimalLabel);
        string Key(TimelineJoinGraphic join) => TimelineMarksLayout.JoinContentKey(join.Transition, join.AudioOffset, join.MinimalLabel, "Light");
        Assert.NotEqual(Key(dip), Key(dissolve));
        Assert.NotEqual(Key(Join(JoinTransition.Cut, -.4)), Key(Join(JoinTransition.Cut, .4)));
        Assert.Equal(Key(Join(JoinTransition.Cut, -.4)), Key(Join(JoinTransition.Cut, -.2)));
        Assert.NotEqual(TimelineMarksLayout.JoinGlyph(dip.Transition, dip.AudioOffset).SelectMany(line => line),
            TimelineMarksLayout.JoinGlyph(dissolve.Transition, dissolve.AudioOffset).SelectMany(line => line));
    }

    /// <summary>L7: an unchanged redraw is bounded by the joins in view. The join cache builds once per story revision, so 100
    /// redraws read the parts once; after panning one join at a time through 300, each redraw collapses only the control that
    /// left, and one panned back is shown again without collapsing any.</summary>
    [Fact]
    public void AnUnchangedRedrawTouchesOnlyTheJoinsInView()
    {
        var parts = Enumerable.Range(0, 301).Select(n => new ClipPart($"p{n}", "a", "b", AudioOffsetSeconds: -.4)).ToArray();
        var reads = 0;
        IReadOnlyList<TimelineJoinGraphic> Build() => Enumerable.Range(1, 300).Select(n => { reads++; return new TimelineJoinGraphic(parts[n], n, n * 4.0); }).ToArray();
        var story = new object();
        var cache = new TimelineJoinCache();
        for (var draw = 0; draw < 100; draw++) cache.Joins(story, true, Build);
        Assert.Equal(300, reads);
        var shown = new TimelineShownKeys<int>();
        var collapsed = 0;
        for (var number = 2; number <= 301; number++) collapsed += shown.Leaving(new HashSet<int> { number }).Count;
        Assert.Equal(299, collapsed);
        Assert.Empty(shown.Leaving(new HashSet<int> { 301 }));
        Assert.Equal([301], shown.Leaving(new HashSet<int> { 300 }));
        Assert.Empty(shown.Leaving(new HashSet<int> { 300, 301 }));
        Assert.Equal([300, 301], shown.Leaving(new HashSet<int>()).Order());
    }

    /// <summary>M1: the join row looks up the open join only when the selection or the story changes, never on a redraw. With
    /// nothing open, or after Done, a redraw or a pan reads no part; with Part 301 of a 301-part story open, a redraw of the
    /// same story reads none and one of a new story reads only the part it had, so its work never grows with the story.</summary>
    [Fact]
    public void TheJoinRowReadsNoPartsOnARedraw()
    {
        var parts = new CountedParts(Enumerable.Range(0, 301).Select(n => new ClipPart($"p{n}", "a", "b")).ToArray());
        var selection = new TimelineJoinSelection();
        var story = new object();
        ClipPart? Redraw(object revision) => selection.Current(revision, "story", () => parts);
        for (var draw = 0; draw < 5; draw++) Assert.Null(Redraw(draw % 2 == 0 ? story : new object()));
        Assert.Equal(0, parts.Reads);
        selection.Toggle("story", "p300", 300);
        Assert.Equal("p300", Redraw(story)?.Id);
        var reads = new List<int>();
        for (var draw = 0; draw < 6; draw++)
        {
            var before = parts.Reads;
            Assert.Equal("p300", Redraw(draw < 3 ? story : new object())?.Id);
            reads.Add(parts.Reads - before);
        }
        Assert.Equal([0, 0, 0, 1, 1, 1], reads);
        Assert.Null(selection.Current(story, "other clip", () => parts));
        selection.Close();
        parts.Reads = 0;
        for (var draw = 0; draw < 5; draw++) Assert.Null(Redraw(draw % 2 == 0 ? story : new object()));
        Assert.Equal(0, parts.Reads);
        selection.Toggle("story", "p300", 300);
        selection.Toggle("story", "p300", 300);
        Assert.Null(Redraw(new object()));
        Assert.Equal(0, parts.Reads);
        // A part that moved is still found, once; one that left closes nothing but shows no row.
        selection.Toggle("story", "p300", 300);
        var moved = new CountedParts([.. parts.Items.Take(5), parts.Items[300], .. parts.Items.Skip(5).Take(295)]);
        Assert.Equal("p300", selection.Current(new object(), "story", () => moved)?.Id);
        Assert.Null(selection.Current(new object(), "story", () => new CountedParts(parts.Items.Take(300).ToArray())));
        var joins = ControlSource("TimelineView.StoryJoins.cs");
        AssertInOrder(joins, "done.Click += (_, _) => { joinSelection.Close(); RefreshStoryJoinRow(); };",
            "joinSelection.Toggle(clip.Id, parts[partNumber - 1].Id, partNumber - 1);",
            "private ClipPart? CurrentStoryJoin => joinSelection.Current(story, model?.State?.ActiveClipId,", "private void RefreshStoryJoinRow()",
            "if (CurrentStoryJoin is not { } part)");
        Assert.DoesNotContain("joinPartId", joins);
    }

    /// <summary>K11, L9: the control itself stacks V1's seams over the populated filmstrip over the video pieces, keys each join's
    /// content by the live theme so a theme switch rebuilds its glyph's brush, keeps one set of seam targets across draws, and
    /// shows a join control again when it returns from Collapsed. A WinUI control cannot be created in this test process, so
    /// this follows TimelineTests' source-order pattern (TimelineControlSource, AssertSourceOrder) on the control's own code.</summary>
    [Fact]
    public void TheControlWiresItsLayersThemeTargetsAndJoinControls()
    {
        var view = ControlSource("TimelineView.cs");
        var graphics = ControlSource("TimelineView.Graphics.cs");
        AssertInOrder(view, "[\"video\"] = videoDrawing, [\"filmstrip\"] = filmstrip, [\"videoSeams\"] = videoSeamDrawing,",
            "foreach (var layer in TimelineMarksLayout.LaneLayers) laneDrawing.Children.Add(laneLayers[layer]);",
            "foreach (var image in thumbnails) filmstrip.Children.Add(image);", "ActualThemeChanged += (_, _) => { ApplyBrushes(); Draw(); };");
        AssertInOrder(graphics, "private readonly TimelineKeyedTargets<double, TextBlock> seamTargets = new();", "private void DrawSeamTargets(",
            "TimelineMarksLayout.Seams(tile.SeamMarks,", "seamTargets.Update(",
            "private string ThemeKey => Ui.HighContrast ? \"HighContrast:\" + Ui.HighContrastScheme : ActualTheme.ToString();",
            "TimelineMarksLayout.JoinContentKey(join.Transition, join.AudioOffset, text, ThemeKey);", "if (button.Tag is string shown && shown == key) return;",
            "button.Tag = key;", "TimelineMarksLayout.JoinGlyph(join.Transition, join.AudioOffset);", "Stroke = Brush(\"VcTextPrimaryBrush\")");
        Assert.DoesNotContain("new TimelineKeyedTargets", graphics[graphics.IndexOf("private void DrawSeamTargets(", StringComparison.Ordinal)..]);
        AssertInOrder(view, "foreach (var place in joinPlaces)", "visibleJoins.Add(number);", "var button = StoryJoinButton(number);",
            "button.Visibility = Visibility.Visible;", "SetJoinContent(button, place.Join, place.Text);",
            "foreach (var number in shownJoins.Leaving(visibleJoins)) joinButtons[number].Visibility = Visibility.Collapsed;");
    }

    /// <summary>L11: while a scope change animates, the tile spans both windows under a moving transform, so its seams are not
    /// shown; the final draw, after the animation stops, picks and snaps them for the view it ends on. Path 6 is the coral.</summary>
    [Fact]
    public void SeamsWaitForTheEndOfAScopeAnimation()
    {
        var plan = new EditPlan(100, 1000, [new MediaInterval(100, 200)], [new MediaInterval(0, 100), new MediaInterval(200, 1000)], 900, []);
        var tile = new TimelineTileCache().Get(plan, null, new TimelineWindow(0, 10), 100, true);
        Assert.Same(tile.Seams, new TimelineMediaGeometry<TimelineMark[]>(tile, (marks, _) => marks).Paths[6]);
        var view = ControlSource("TimelineView.cs");
        AssertInOrder(view, "if (fraction >= 1) { animation.Stop(); Draw(); }");
        AssertInOrder(view, "rendered = animation.IsEnabled ?", "var tile = scene.Tiles.Get(", "var seamsShown = !animation.IsEnabled;",
            "mediaPaths[6].Visibility = videoSeams.Visibility = audioSeamEdges.Visibility = videoSeamEdges.Visibility =",
            "seamsShown ? Visibility.Visible : Visibility.Collapsed;");
    }

    /// <summary>M4: a trim handle or item press that interrupts a scope animation stops it and draws once at the view it
    /// stopped on, as <c>ChangeWindow</c> does, before the drag starts. That draw is not animating, so it shows the seams the
    /// animation hid while the drag is held. Natural completion is <see cref="SeamsWaitForTheEndOfAScopeAnimation"/>.</summary>
    [Fact]
    public void APressThatStopsAScopeAnimationShowsTheSeams()
    {
        var view = ControlSource("TimelineView.cs");
        AssertInOrder(view, "private void InterruptScopeAnimation()", "if (!animation.IsEnabled) return;", "animation.Stop(); Draw();");
        AssertInOrder(view, "handle.PointerPressed += (_, args) =>", "InterruptScopeAnimation();", "trimSession = new(model, id); trimming = true;",
            "handle.CapturePointer(args.Pointer);", "handle.PointerMoved +=");
        AssertInOrder(view, "rendered = animation.IsEnabled ?", "var seamsShown = !animation.IsEnabled;");
        AssertInOrder(ControlSource("TimelineView.Items.cs"), "private bool ItemPressed(",
            "InterruptScopeAnimation(); slider.Focus(FocusState.Pointer); slider.CapturePointer(args.Pointer);", "private bool ItemMoved(");
        Assert.DoesNotContain("trimStart = start; animation.Stop();", view);
    }

    /// <summary>A double-click restores the drawn seam on an open Parts or Voice row (G18, K2, L1): the snapped mark within
    /// 16 epx, not a cut the shared rule left out, clipped, or hid while the scope animates, and not a sliver, the join
    /// row, or a row scrolled out of the view.</summary>
    [Fact]
    public void EditedSeamHitsOnlyAVisibleSnappedMarkOnOpenPartsOrVoice()
    {
        var clustered = new TimelinePieces([
            new TimelinePiece(new(0, 1), new(0, 1)),
            new TimelinePiece(new(1.5, 2), new(1, 1.5)),
            new TimelinePiece(new(2.2, 3), new(1.2, 2))
        ]);
        var marks = TimelineGraphics.SeamMarks(clustered, 0, 10, 100);
        var drawn = Assert.Single(marks);
        Assert.Equal(1, drawn.Cut.Time, 6);
        Assert.Equal(1, drawn.Hidden);
        var (metrics, collapsed) = OpenLanes();
        var voice = metrics.AudioTop + 4;
        Assert.Equal(drawn.Cut.Time, Hit(drawn.X, voice, metrics, collapsed, marks).Cut.Time);
        Assert.Equal(drawn.Cut.Time, Hit(12, voice, metrics, collapsed, marks).Cut.Time);
        Assert.Equal(drawn.Cut.Time, Hit(drawn.X + TimelineGraphics.MinimumHitTarget / 2, voice, metrics, collapsed, marks).Cut.Time);
        Assert.Null(TimelineMarksLayout.EditedSeam(drawn.X + TimelineGraphics.MinimumHitTarget / 2 + .1, voice, metrics, 0, metrics.Height, collapsed, marks, true));
        Assert.Equal(drawn.Cut.Time, Hit(drawn.X, metrics.VideoTop + 4, metrics, collapsed, marks).Cut.Time);
        Assert.Null(TimelineMarksLayout.EditedSeam(drawn.X, metrics.JoinTop + 2, metrics, 0, metrics.Height, collapsed, marks, true));
        Assert.Null(TimelineMarksLayout.EditedSeam(drawn.X, voice, metrics, 0, metrics.Height, collapsed, marks, false));
        Assert.Null(TimelineMarksLayout.EditedSeam(drawn.X, metrics.VideoTop + 4, metrics, metrics.AudioTop, metrics.AudioHeight, collapsed, marks, true));
        Assert.Equal(drawn.Cut.Time, Hit(drawn.X, voice, metrics, collapsed, marks, metrics.AudioTop, metrics.AudioHeight).Cut.Time);

        var partsClosed = new HashSet<TimelineLane>(collapsed) { TimelineLane.V1 };
        var sliver = TimelineLayout.Tracks(1, null, null, partsClosed, TimelineMarksLayout.JoinRowHeight);
        Assert.Null(TimelineMarksLayout.EditedSeam(drawn.X, sliver.VideoTop + 2, sliver, 0, sliver.Height, partsClosed, marks, true));
        Assert.Equal(drawn.Cut.Time, TimelineMarksLayout.EditedSeam(drawn.X, sliver.AudioTop + 4, sliver, 0, sliver.Height, partsClosed, marks, true)!.Value.Cut.Time);

        var plan = new EditPlan(100, 120, [new MediaInterval(50, 60), new MediaInterval(63, 70)],
            [new MediaInterval(0, 50), new MediaInterval(60, 63), new MediaInterval(70, 120)], 103, []);
        var fractional = TimelineGraphics.SeamMarks(new TimelinePieces(new RenderTimeline.Legacy(plan)), .479, 100, 100, 1.25, .75);
        var shown = Assert.Single(fractional);
        Assert.Equal(.53, shown.Cut.Time, 3);
        var hidden = TimelineGraphics.ClosedCuts(new TimelinePieces(new RenderTimeline.Legacy(plan))).Single(cut => Math.Abs(cut.Time - shown.Cut.Time) > .001);
        var hiddenX = (hidden.Time - .479) * 100;
        Assert.Equal(shown.Cut.Time, Hit(hiddenX, voice, metrics, collapsed, fractional).Cut.Time);
        Assert.Equal(shown.Cut.Time, Hit(shown.X, voice, metrics, collapsed, fractional).Cut.Time);
        Assert.Null(TimelineMarksLayout.EditedSeam(shown.X + 40, voice, metrics, 0, metrics.Height, collapsed, fractional, true));
    }

    /// <summary>The seam restores only its own cut, a clustered neighbour stays cut, Undo puts it back, and Source, a
    /// read-only project and a busy editor keep the behaviour they already had.</summary>
    [Fact]
    public void RestoringASeamReturnsThatCutsWordsAndUndoes()
    {
        var early = CutIds(4);
        var late = CutIds(6);
        var model = Take();
        model.Apply(new EditOperation.RestoreCuts());
        model.Select(4); model.CutSelection();
        model.Select(6); model.CutSelection();
        var pieces = new TimelinePieces(new RenderTimeline.Legacy(TimelineLayout.Plan(model)));
        var duration = Math.Max(.001, pieces.EditedDuration);
        var separated = TimelineGraphics.SeamMarks(pieces, 0, 8000 / duration, 8000);
        Assert.Equal(2, separated.Count);
        var gap = separated[1].Cut.Time - separated[0].Cut.Time;
        var width = TimelineGraphics.SeamSpacing * duration / gap * .5;
        var clustered = TimelineGraphics.SeamMarks(pieces, 0, width / duration, width);
        var drawn = Assert.Single(clustered);
        Assert.Equal(separated[0].Cut.Time, drawn.Cut.Time, 6);
        Assert.True(drawn.Hidden >= 1);
        var bothWords = model.State!.CutWordIds.Order(StringComparer.Ordinal).ToArray();
        var bothPauses = model.State.CutPauseIds.Order(StringComparer.Ordinal).ToArray();
        Assert.True(model.RestoreTimelineCut(drawn.Cut.Time, true, .5 * duration / width));
        Assert.Equal(early.Words, bothWords.Except(model.State.CutWordIds).Order(StringComparer.Ordinal));
        Assert.Equal(early.Pauses, bothPauses.Except(model.State.CutPauseIds).Order(StringComparer.Ordinal));
        Assert.Equal(late.Words, model.State.CutWordIds.Order(StringComparer.Ordinal));
        Assert.Equal(late.Pauses, model.State.CutPauseIds.Order(StringComparer.Ordinal));
        Assert.Equal("Restore cut", model.UndoActionName);
        model.Undo();
        Assert.Equal(bothWords, model.State.CutWordIds.Order(StringComparer.Ordinal));
        Assert.Equal(bothPauses, model.State.CutPauseIds.Order(StringComparer.Ordinal));

        Assert.True(model.RestoreTimelineCut(separated[1].Cut.Time, true, .5 * duration / 8000));
        Assert.Equal(late.Words, bothWords.Except(model.State.CutWordIds).Order(StringComparer.Ordinal));
        Assert.Equal(early.Words, model.State.CutWordIds.Order(StringComparer.Ordinal));
        model.Undo();

        var steps = model.CanUndo;
        model.Busy = true;
        Assert.False(model.RestoreTimelineCut(separated[0].Cut.Time, true, .5));
        Assert.Equal(steps, model.CanUndo);
        Assert.Equal(bothWords, model.State.CutWordIds.Order(StringComparer.Ordinal));
        model.Busy = false;
        model.SetMediaUnavailable(true);
        Assert.False(model.RestoreTimelineCut(separated[0].Cut.Time, true, .5));
        Assert.Equal(bothWords, model.State.CutWordIds.Order(StringComparer.Ordinal));

        var source = Take();
        source.Apply(new EditOperation.RestoreCuts());
        source.Select(4); source.CutSelection();
        source.Select(6); source.CutSelection();
        var word = source.Words[4];
        Assert.True(source.RestoreTimelineCut((word.Start + word.End) / 2, false, 0));
        Assert.DoesNotContain(word.Id, source.State!.CutWordIds);
        Assert.Contains(source.Words[6].Id, source.State.CutWordIds);
        Assert.Null(source.UndoActionName);
        source.Undo();
        Assert.Contains(word.Id, source.State.CutWordIds);
    }

    /// <summary>An item under the pointer opens, and a read-only or busy editor restores nothing. Edited uses the visible
    /// snapped marks; Source still restores the cut under the pointer.</summary>
    [Fact]
    public void TheTimelineRestoresASeamOnlyWhenThePointerMissesAnItem()
    {
        var view = ControlSource("TimelineView.cs");
        AssertInOrder(view, "slider.DoubleTapped += RestoreCut;", "private void RestoreCut(",
            "if (HitItem(args.GetPosition(track)) is { } hit) { OpenItem(hit.Item); args.Handled = true; return; }",
            "if (model is null || model.IsReadOnly || model.Busy) return;",
            "TimelineMarksLayout.EditedSeam(point.X, point.Y, metrics, laneScroll.VerticalOffset, laneScroll.ViewportHeight, CollapsedLanes(), visibleSeams, !animation.IsEnabled)",
            "model.RestoreTimelineCut(seam.Cut.Time, true, 0.5 * view.Duration / Math.Max(1, track.ActualWidth))",
            "model.RestoreTimelineCut(source, false, 0)");
        AssertInOrder(view, "var seamsShown = !animation.IsEnabled;", "visibleSeams = seamsShown && Edited ? tile.SeamMarks : [];");
    }

    private static TimelineSeamMark Hit(double x, double y, TimelineTrackGeometry metrics, IReadOnlySet<TimelineLane> collapsed,
        IReadOnlyList<TimelineSeamMark> marks, double scroll = 0, double viewport = 0) =>
        TimelineMarksLayout.EditedSeam(x, y, metrics, scroll, viewport > 0 ? viewport : metrics.Height, collapsed, marks, true)!.Value;

    private static (TimelineTrackGeometry Metrics, IReadOnlySet<TimelineLane> Collapsed) OpenLanes()
    {
        var collapsed = TimelineMarksLayout.Collapsed(false, None, false);
        return (TimelineLayout.Tracks(1, null, null, collapsed, TimelineMarksLayout.JoinRowHeight), collapsed);
    }

    private readonly record struct CutSnapshot(string[] Words, string[] Pauses);

    private static CutSnapshot CutIds(int index)
    {
        var model = Take();
        model.Apply(new EditOperation.RestoreCuts());
        model.Select(index);
        model.CutSelection();
        return new(model.State!.CutWordIds.Order(StringComparer.Ordinal).ToArray(), model.State.CutPauseIds.Order(StringComparer.Ordinal).ToArray());
    }

    private static EditorViewModel Take()
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var path = Path.Combine(directory.FullName, "shared", "fixtures", "projects", "interview-take.voxclip");
            if (File.Exists(path)) return new(ProjectSerialization.Deserialize(File.ReadAllText(path)), DemoProject.Reduce, DemoProject.Summarize);
        }
        throw new FileNotFoundException("Shared project fixture not found.");
    }

    /// <summary>A story's parts that count each part read, by index or in a loop.</summary>
    private sealed class CountedParts(IReadOnlyList<ClipPart> parts) : IReadOnlyList<ClipPart>
    {
        public int Reads;
        public IReadOnlyList<ClipPart> Items => parts;
        public int Count => parts.Count;
        public ClipPart this[int index] { get { Reads++; return parts[index]; } }
        public IEnumerator<ClipPart> GetEnumerator()
        {
            foreach (var part in parts) { Reads++; yield return part; }
        }
        System.Collections.IEnumerator System.Collections.IEnumerable.GetEnumerator() => GetEnumerator();
    }

    private static string ControlSource(string file) =>
        File.ReadAllText(Path.Combine(Path.GetDirectoryName(VoxClip.Core.Services.Project.SharedResources.ResolveRoot())!, "apps/windows/src/VoxClip.WinUI/Controls", file));

    private static void AssertInOrder(string source, params string[] markers)
    {
        var offset = 0;
        foreach (var marker in markers)
        {
            var index = source.IndexOf(marker, offset, StringComparison.Ordinal);
            Assert.True(index >= 0, $"Missing or out of order: {marker}");
            offset = index + marker.Length;
        }
    }
}
#endif
