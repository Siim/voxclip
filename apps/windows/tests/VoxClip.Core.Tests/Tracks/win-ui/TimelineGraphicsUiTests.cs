#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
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
