#if WIN_UI_TESTS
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
        var marks = TimelineMarksLayout.Build(joins, window, 1000, []);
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
        var seams = TimelineMarksLayout.Seams(new TimelinePieces(new RenderTimeline.Legacy(plan)), window, 500);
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
            Assert.All(tile.Baseline, line => Assert.True(line.Y == 14.5 && line.Height == 1 && line.Width > 0));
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
        Assert.Equal(marks.Select(mark => mark.X - 2), tile.Seams.Select(seam => seam.X));
        Assert.Equal(marks.Select(mark => mark.Cut.Time), TimelineMarksLayout.Seams(tile.Pieces, window, 100).Select(seam => seam.Key));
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
        var (places, lines) = TimelineMarksLayout.PlanJoins(joins, new TimelineWindow(0, 20), 400, speech, Measure);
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
            var (shown, _) = TimelineMarksLayout.PlanJoins([joins[0]], new TimelineWindow(start, start + 20), 400, speech, Measure);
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
        var marks = TimelineMarksLayout.Build(joins, new TimelineWindow(6.5, 10), 350, []);
        Assert.Single(marks.Steps);
        Assert.Empty(marks.Ramps);
        Assert.Empty(TimelineMarksLayout.Build(joins, new TimelineWindow(7.5, 10), 250, []).Steps);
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
        var marks = TimelineMarksLayout.Build([], new TimelineWindow(0, 5), 500, tile.Gaps);
        Assert.Equal(tile.Gaps.Select(gap => (gap.X, gap.X + gap.Width)), marks.Hatches);
        var stripes = TimelineMarksLayout.HatchStripes(100, 130, 10, 30);
        Assert.NotEmpty(stripes);
        Assert.All(stripes, stripe => Assert.True(stripe.X1 >= 100 - 1e-9 && stripe.X2 <= 130 + 1e-9));
    }
}
#endif
