#if WIN_UI_TESTS
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class TimelineTests
{
    [Fact]
    public void ReviewMarkerOnlyOpensOnAnUnclaimedClickInsideItsBounds()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/agent-chat/pending-turn.voxclip"));
        var entry = Assert.Single(AgentProposalChange.Pending(project));
        var marker = new TimelineReviewGesture();
        marker.Targets.Add((entry, new RectD(10, 5, 20, 10)));

        marker.Begin(11, 10, TimelineItemGesture.Start);
        Assert.Null(marker.Release(11, 10));
        marker.Begin(29, 10, TimelineItemGesture.End);
        Assert.Null(marker.Release(29, 10));
        marker.Begin(11, 10, TimelineItemGesture.FadeIn);
        Assert.Null(marker.Release(11, 10));
        marker.Begin(17, 10, TimelineItemGesture.Move);
        marker.Move(22, 10);
        Assert.Null(marker.Release(17, 10));
        marker.Begin(11, 10, TimelineItemGesture.Move);
        Assert.Null(marker.Release(9, 10));
        marker.Begin(17, 10, TimelineItemGesture.Move);
        Assert.Same(entry, marker.Release(17, 10));
    }

    [Fact]
    public void SelectedAudioRangePressOpensItsMarkerOnAPlainClick()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/agent-chat/pending-turn.voxclip"));
        var entry = Assert.Single(AgentProposalChange.Pending(project));
        var marker = new TimelineReviewGesture();
        marker.Targets.Add((entry, new RectD(10, 5, 20, 10)));

        marker.Begin(20, 13, TimelineItemGesture.Move);
        Assert.Same(entry, marker.Release(20, 13));
        marker.Begin(20, 13, TimelineItemGesture.Move);
        marker.Move(26, 13);
        Assert.Null(marker.Release(20, 13));
        marker.Begin(20, 13, TimelineItemGesture.Duplicate);
        Assert.Null(marker.Release(20, 13));
        marker.Begin(20, 13, TimelineItemGesture.Volume);
        Assert.Null(marker.Release(20, 13));
    }

    [Fact]
    public void TimelineCanShrinkToItsLaneScrollViewport()
    {
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        var control = File.ReadAllText(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Controls/TimelineView.cs"));
        Assert.DoesNotContain("MinHeight = preferredHeight", control);
    }

    [Fact]
    public void CanSeekAndPreviewACutInTheSecondRecording()
    {
        var model = ClipSemanticsTests.RecordingOpening();
        model.Select(model.Index("r2.w18"));
        model.Select(model.Index("r2.w21"), extend: true);
        Assert.True(model.AddSelectionAsPart());
        model.Select(model.Index("r2.w18"));
        var seek = model.ClampProjectTime(model.SourceTime);
        var cut = Assert.IsType<TimeRange>(model.PreviewCutRange());
        Assert.True(cut.Start <= seek && seek < cut.End);
        Assert.Equal(model.RecordingRegions[1].Key, model.RecordingClock!.LocalTime(seek)?.Key);
        Assert.Equal(model.ClampProjectTime(seek + 3), cut.End);
    }

    [Fact]
    public void RecordingLineEditsUpdateTimelineSeamsAndUndoRestoresThem()
    {
        var model = ClipSemanticsTests.RecordingReference();
        Assert.True(model.StartFromRecording(model.RecordingRegions[0].Key));
        var opening = Assert.Single(model.RecordingClipLines, line => line.FirstId == "w1");
        string[] Seams() => new TimelineStory(model, TimelineLayout.Plan(model)).Seams(true).Select(seam => seam.Label).ToArray();

        var initial = Seams();
        Assert.True(model.UseRecordingLineVersion(opening, Assert.Single(opening.Alternatives).Key));
        Assert.Equal("Use version", model.UndoActionName);
        var afterSwap = Seams();
        Assert.Single(afterSwap, label => label.StartsWith("→ 0007"));
        var solo = Assert.Single(model.OtherRecordingLines, run => run.StartWordId == "r2.w18");
        Assert.True(model.InsertRecordingLine(solo));
        Assert.Equal("Add part", model.UndoActionName);
        Assert.Single(Seams(), label => label.StartsWith("→ 0010"));
        model.Undo();
        Assert.Equal(afterSwap, Seams());
        model.Undo();
        Assert.Equal(initial, Seams());
    }

    [Fact]
    public void RecordingSeamsAndOverviewUseLocalClockAndFollowUndoablePartEdits()
    {
        var model = ClipSemanticsTests.RecordingOpening();
        model.Select(model.Index("r2.w18"));
        model.Select(model.Index("r2.w21"), extend: true);
        Assert.Equal("Add to Clip 1 as Part", model.RecordingPartSelectionTitle);
        Assert.True(model.AddSelectionAsPart());
        Assert.Equal("Add part", model.UndoActionName);
        var partId = model.ClipParts[1].Id;
        var added = new TimelineStory(model, TimelineLayout.Plan(model));
        Assert.Equal("Lands between recordings · move it onto a recording's words.", model.RecordingGapReason(5.5));
        Assert.Null(model.RecordingGapReason(6.5));
        Assert.Equal(["0007", "0010"], added.RecordingOverview.Select(row => row.Recording.Label));
        var local = Assert.Single(added.RecordingOverview[1].Parts);
        Assert.Equal(2.5, local.Range.Start, 2);
        Assert.Equal("→ 0010 0:02", Assert.Single(added.Seams(false)).Label);
        Assert.Equal(3, Assert.Single(added.Seams(true)).Width);
        Assert.True(model.MovePart(partId, 0));
        Assert.Equal("Move part", model.UndoActionName);
        Assert.Equal(partId, new TimelineStory(model, TimelineLayout.Plan(model)).Bands(true)[0].Part.Id);
        model.Undo();
        Assert.Equal(partId, model.ClipParts[1].Id);
        Assert.True(model.RemovePart(partId));
        Assert.Equal("Remove part", model.UndoActionName);
        Assert.Single(model.ClipParts);
        model.Undo();
        Assert.Equal(partId, model.ClipParts[1].Id);
        model.Undo();
        Assert.Single(model.ClipParts);
    }

    [Fact]
    public void MusicContourUsesTheStagedRenderedClockOrFallsBackToKeptWords()
    {
        double[] fallback = [-1, -2, -3];
        double[] staged = [-12, -4, -8];
        Assert.Equal(-8, TimelineItemEditing.DuckingDbAt(.02, staged, new(2), fallback)!.Value, 10);
        Assert.Equal(-3d, TimelineItemEditing.DuckingDbAt(.02, null, new(2), fallback));
        Assert.Null(TimelineItemEditing.DuckingDbAt(.02, [], new(2), fallback));
    }

    [Fact]
    public void StoryTimelineKeepsPartJumpsSeparateFromCutsOnBothAxes()
    {
        var model = ClipSemanticsTests.Story();
        var plan = TimelineLayout.Plan(model);
        var timeline = new TimelineStory(model, plan);
        Assert.Equal(3.15, timeline.SourceAt(0, true), 4);
        var seam = Assert.Single(timeline.Seams(true));
        Assert.Equal(3, seam.Width);
        Assert.Equal("↶ 0:00", seam.Label);
        Assert.Equal(0.475, seam.Position, 4);
        Assert.Equal(0.18, timeline.SourceAt(seam.Position, true), 4);
        Assert.Equal(["first", "second"], timeline.Bands(false).Select(band => band.Part.Id));
        Assert.Equal([3.2, 0.3], timeline.Overview.Select(band => band.Range.Start));
        Assert.Equal(0.655, timeline.Display(0.36, false), 4);
        Assert.Equal(0.36, timeline.SourceAt(0.655, false), 4);
        Assert.Empty(new TimelineTileCache().Get(plan, null, new(0, plan.Duration), 600, true, timeline).Seams);
    }

    [Fact]
    public void StoryPlayheadFollowsThePaddingOnBothSidesOfAPartJoin()
    {
        var model = ClipSemanticsTests.Story();
        var timeline = new TimelineStory(model, TimelineLayout.Plan(model));
        var seam = Assert.Single(timeline.Seams(true));
        var tail = seam.Position - 0.02;
        var lead = seam.Position + 0.02;
        Assert.True(timeline.SourceAt(tail, true) > model.ClipParts[0].End);
        Assert.True(timeline.SourceAt(lead, true) < model.ClipParts[1].Start);
        Assert.Equal(tail, timeline.Display(timeline.SourceAt(tail, true), true), 4);
        Assert.Equal(lead, timeline.Display(timeline.SourceAt(lead, true), true), 4);
    }

    [Fact]
    public void StoryTimelineUsesRenderedPartLengthsAndKeepsAnInternalCutThin()
    {
        var model = ClipSemanticsTests.Story();
        model.SelectPart("second");
        model.Select(2);
        model.SetClipEdgeAtCaret(false);
        Assert.True(model.Apply(new EditOperation.SetWordCuts(["w2"], true)));
        var plan = TimelineLayout.Plan(model);
        var offset = (long)(plan.SampleRate / 2);
        var pieces = new TimelinePieces(new RenderTimeline.Legacy(plan)).Pieces.Select((piece, index) => new VoiceLabOutputPiece(
            index == 0 ? VoiceLabOutputPieceKind.Synth : VoiceLabOutputPieceKind.Source,
            (long)Math.Round(piece.Source.Start * plan.SampleRate), (long)Math.Round(piece.Source.End * plan.SampleRate),
            (long)Math.Round(piece.Edited.Start * plan.SampleRate) + (index == 0 ? 0 : offset),
            (long)Math.Round(piece.Edited.End * plan.SampleRate) + offset, null, null, null)).ToArray();
        var rendering = new RenderTimeline.VoiceLab(new(plan.SampleRate, plan.TotalSamples, pieces, [], VoiceLabOutputScope.Clip("clip-main"))
        { PartSeams = plan.PartSeams.Select(seam => seam + offset).ToArray() });
        var story = new TimelineStory(model, plan, rendering);

        Assert.Equal(0.975, Assert.Single(story.Seams(true)).Position, 4);
        Assert.Equal(rendering.Duration, story.Duration(true), 4);
        Assert.Equal(0.18, story.SourceAt(0.975, true), 4);
        Assert.InRange(story.Display(3.3, true), 0.30, 0.32);
        var cut = Assert.Single(new TimelineTileCache().Get(plan, null, new(0, rendering.Duration), 600, true, story).Seams);
        Assert.Equal(2, cut.Width); // A closed cut stays a 2 epx coral seam beside the 3 epx part seam (issue #136).
        Assert.True(cut.X > 600 * 0.975 / rendering.Duration);
        Assert.Single(story.OpenCuts);
    }
    [Theory]
    [InlineData(100, 20, 30, 18.5, 31.5)]
    [InlineData(100, 20, 60, 17, 63)]
    [InlineData(100, 0, 10, 0, 11.5)]
    [InlineData(100, 95, 100, 93.5, 100)]
    public void ScopeZoomPadsAndClamps(double duration, double start, double end, double expectedStart, double expectedEnd)
    {
        var window = TimelineLayout.Window(duration, start, end);
        Assert.Equal(expectedStart, window.Start);
        Assert.Equal(expectedEnd, window.End);
        Assert.Equal(start, window.Time(window.X(start, 800), 800), 8);
    }

    [Fact]
    public void HatchSpacingAndOpacityDistinguishCuts()
    {
        Assert.Equal(6, TimelineLayout.HatchPeriod(false));
        Assert.Equal(9, TimelineLayout.HatchPeriod(true));
        Assert.Equal(0.16, TimelineLayout.CutOpacity(false));
        Assert.Equal(0.1, TimelineLayout.CutOpacity(true));
        Assert.Equal("22 seconds of 2 minutes 10 after cuts, 8 cuts", TimelineLayout.ValueText(22, 130, 8, true));
    }
    [Fact]
    public void ClipBracketsSitFifteenPixelsAboveTheTrackWithCenteredBadges()
    {
        Assert.Equal(15, TimelineLayout.TrackTop - TimelineLayout.BracketTop);
        Assert.Equal(TimelineLayout.BracketTop, TimelineLayout.BadgeTop + 18 / 2.0);
        Assert.True(TimelineLayout.BracketTop + 6 < TimelineLayout.TrackTop);
    }

    [Fact]
    public void KeyboardStepsWordsAndSentences()
    {
        var words = new[] { Word(0, "One"), Word(1, "two."), Word(2, "Three"), Word(3, "four!"), Word(4, "Five") };
        Assert.Equal(1, TimelineLayout.Step(words, 0, 1, false));
        Assert.Equal(2, TimelineLayout.Step(words, 0, 1, true));
        Assert.Equal(2, TimelineLayout.Step(words, 3, -1, true));
        Assert.Equal(0, TimelineLayout.Step(words, 2, -1, true));
        Assert.Equal(4, TimelineLayout.Step(words, 4, 1, true));
        Assert.Equal(-1, TimelineLayout.Step([], 0, 1, false));
    }

    [Fact]
    public void TrimDragCommitsOnlyItsFinalRangeAndUndoesOnce()
    {
        var project = Fixture();
        var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [], ActiveClipId = null } });
        model.Select(3); model.Select(8, true);
        var id = model.MakeClip()!;
        var before = model.Clips.Single().Clip;
        var range = TimelineLayout.Trim(3, 8, 9, model.Words.Count, false);
        range = TimelineLayout.Trim(range.First, range.Last, 11, model.Words.Count, false);
        Assert.Equal(before, model.Clips.Single().Clip);
        Assert.True(TimelineLayout.CommitTrim(model, id, range.First, range.Last));
        Assert.Equal("Trim clip", model.UndoActionName);
        Assert.Equal(model.Words[11].Id, model.Clips.Single().Clip.EndWordId);
        Assert.False(TimelineLayout.CommitTrim(model, id, range.First, range.Last));
        model.Undo();
        Assert.Equal(before, model.Clips.Single().Clip);
        model.Undo();
        Assert.Empty(model.Clips);
    }

    [Theory]
    [InlineData("Move", "Move sound", 2.5)]
    [InlineData("Duplicate", "Duplicate sound", 2.5)]
    [InlineData("Start", "Trim sound", 2.25)]
    [InlineData("End", "Trim sound", 2.75)]
    [InlineData("FadeIn", "Fade sound", .25)]
    [InlineData("FadeOut", "Fade sound", .25)]
    [InlineData("Slip", "Slip sound", .25)]
    [InlineData("Volume", "Change volume", -9)]
    [InlineData("Keyframe", "Move volume keyframe", .125)]
    [InlineData("Dip", "Dip volume", 6)]
    public void DirectDragPreviewsThenCommitsAndUndoesOnce(string gestureName, string undoName, double expected)
    {
        var model = PlacementModel("sound");
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var layout = TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Source);
        var item = Assert.Single(layout.Items, item => item.Kind == "sound");
        var details = TimelineItemDetails.Read(model.Project, scope, item);
        var gesture = Enum.Parse<TimelineItemGesture>(gestureName);
        var delta = gesture switch
        {
            TimelineItemGesture.Move or TimelineItemGesture.Duplicate => .5,
            TimelineItemGesture.End or TimelineItemGesture.FadeOut => -.25,
            TimelineItemGesture.Keyframe => -.125,
            TimelineItemGesture.Slip => .125,
            _ => .25
        };
        TimelineGestureEdit Build(double change) => TimelineItemEditing.Build(gesture, item, details, [item.Id], layout, session.Plan,
            TimelineAxis.Source, model.Words, delta * change, -3 * change, 2.125, .08, false, details.Points![0], new(2.35, 2.65));
        var early = Build(.5); session.Preview(early.Edits);
        var final = Build(1);
        if (gesture == TimelineItemGesture.Slip) Assert.Equal("Slip +0:00.1 · sound 0:00.1 → 0:00.3", final.Readout);
        if (gesture == TimelineItemGesture.Dip)
        {
            Assert.IsType<TimelineEdit.DipGain>(Assert.Single(final.Edits));
            Assert.Equal("0:02.4–0:02.7 · −3.0 dB", final.Readout);
        }
        Assert.True(session.Preview(final.Edits), session.Reason);
        Assert.Same(session.Baseline, model.Project);
        Assert.False(model.CanUndo);
        Assert.True(session.Commit(), session.Reason);
        Assert.Equal(undoName, model.UndoActionName);
        var effects = model.Project.ClipEffects.Select(ClipEffect.Parse).ToArray();
        var sound = gesture == TimelineItemGesture.Duplicate ? Assert.Single(effects, effect => effect.Id != item.Id.Value) : Assert.Single(effects);
        var actual = gesture switch
        {
            TimelineItemGesture.Move or TimelineItemGesture.Duplicate or TimelineItemGesture.Start => sound.Start,
            TimelineItemGesture.End => sound.End,
            TimelineItemGesture.FadeIn => sound.FadeInSeconds!.Value,
            TimelineItemGesture.FadeOut => sound.FadeOutSeconds!.Value,
            TimelineItemGesture.Slip => sound.MediaOffsetSeconds!.Value,
            TimelineItemGesture.Volume => sound.GainDb!.Value,
            TimelineItemGesture.Keyframe => sound.GainPoints![0].T,
            TimelineItemGesture.Dip => sound.GainPoints!.Count,
            _ => throw new ArgumentOutOfRangeException()
        };
        Assert.Equal(expected, actual, 5);
        model.Undo();
        Assert.False(model.CanUndo);
        Assert.Equal(session.Baseline.ClipEffects[0].GetRawText(), Assert.Single(model.Project.ClipEffects).GetRawText());
        Assert.Equal(undoName, model.RedoActionName);
    }

    [Theory]
    [InlineData(188, false, true, .2166666667, -8, -6, "Move volume keyframe")]
    [InlineData(190, false, true, .2833333333, -8, -6, "Move volume keyframe")]
    [InlineData(187, true, true, .25, -7, -6, "Move volume keyframe")]
    [InlineData(189, true, true, .25, -9, -6, "Move volume keyframe")]
    [InlineData(187, true, false, .25, -8, -5, "Change volume")]
    [InlineData(189, true, false, .25, -8, -7, "Change volume")]
    public void RoutedGainShortcutsEditExactlyOnce(int key, bool controlShift, bool keyframe, double time, double db, double volume, string undoName)
    {
        var model = PlacementModel("sound");
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Source).Items, item => item.Kind == "sound");
        var details = TimelineItemDetails.Read(model.Project, scope, item);
        var shortcut = TimelineKeys.Resolve(key, controlShift, controlShift, false, textFocus: false);
        var edit = TimelineItemEditing.GainShortcut(shortcut, item, session.Plan, details,
            keyframe ? details.Points![0] : null, model.TimelineFrameRate);
        Assert.NotNull(edit);
        Assert.True(session.Commit([edit]), session.Reason);
        var sound = ClipEffect.Parse(Assert.Single(model.Project.ClipEffects));
        Assert.Equal(time, sound.GainPoints![0].T, 5);
        Assert.Equal(db, sound.GainPoints[0].Db);
        Assert.Equal(new GainPoint(.75, -12), sound.GainPoints[1]);
        Assert.Equal(volume, sound.GainDb);
        Assert.Equal(undoName, model.UndoActionName);
        model.Undo();
        Assert.False(model.CanUndo);
        Assert.Equal(session.Baseline.ClipEffects[0].GetRawText(), Assert.Single(model.Project.ClipEffects).GetRawText());
        Assert.Equal(undoName, model.RedoActionName);
    }

    [Fact]
    public void KeyDownDispatchesGainShortcutsBeforeItemNudges()
    {
        var items = TimelineControlSource("TimelineView.Items.cs");
        AssertSourceOrder(items, "KeyDown += (_, args) =>", "var shortcut = TimelineKeys.Resolve((int)args.Key,",
            "if (HandleItemKey(shortcut)) args.Handled = true;");
        AssertSourceOrder(items, "private bool HandleItemKey(", "TimelineItemEditing.GainShortcut(shortcut, item, itemPlan, details, point,",
            "if (gain is TimelineEdit.MoveGainPoint move) CommitKeyframe(item, details, move);", "else CommitItems(gain);", "return true;",
            "if (point is not null && shortcut is TimelineShortcut.EarlierFrame or TimelineShortcut.LaterFrame) return true;",
            "TimelineShortcut.EarlierFrame => new TimelineEdit.Nudge");
        AssertSourceOrder(items, "private bool CommitItems(", "var committed = session.Commit([edit]);", "private bool CommitKeyframe(",
            "if (!CommitItems(edit) || model is null) return false;");
    }

    [Fact]
    public void LevelShortcutKeepsKeyframeBeyondShortenedClipEnd()
    {
        var project = PlacementModel("sound").Project;
        var model = new EditorViewModel(project with { Edits = project.Edits with
        {
            Clips = [Assert.Single(project.Edits.Clips) with { EndWordId = "w5" }]
        } });
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Edited).Items, item => item.Kind == "sound");
        var details = TimelineItemDetails.Read(model.Project, scope, item);
        var point = details.Points![1];
        Assert.True(point.T > TimelineItemEditing.Length(item));

        var edit = TimelineItemEditing.GainShortcut(TimelineShortcut.VolumeUp, item, session.Plan, details, point, 30);

        Assert.NotNull(edit);
        Assert.True(session.Commit([edit]), session.Reason);
        Assert.Equal(new GainPoint(.75, -11), ClipEffect.Parse(Assert.Single(model.Project.ClipEffects)).GainPoints![1]);
        Assert.Equal("Move volume keyframe", model.UndoActionName);
    }

    [Fact]
    public void OneFrameNudgeAtReorderedStoryEndUsesLastPlayedSample()
    {
        var project = PlacementModel("story").Project;
        var clip = Assert.Single(project.Edits.Clips);
        var sound = JsonNode.Parse(Assert.Single(PlacementModel("sound").Project.ClipEffects).GetRawText())!;
        sound["gainPoints"] = new JsonArray(new JsonObject { ["t"] = 29d / 30, ["db"] = -8 });
        var model = new EditorViewModel(project with
        {
            Edits = project.Edits with { Clips = [clip with { Parts = [clip.PlayParts[1], clip.PlayParts[0] with { EndWordId = "w6" }] }] },
            ClipEffects = [JsonSerializer.SerializeToElement(sound)]
        });
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Edited).Items, item => item.Kind == "sound");
        var details = TimelineItemDetails.Read(model.Project, scope, item);
        var point = Assert.Single(details.Points!);
        Assert.Equal(session.Plan.Duration, item.EditedIntervals[^1].End);

        var edit = Assert.IsType<TimelineEdit.MoveGainPoint>(TimelineItemEditing.GainShortcut(TimelineShortcut.LaterFrame,
            item, session.Plan, details, point, 30));

        Assert.Equal(3 - 1 / session.Plan.SampleRate, edit.ToSource);
        Assert.True(session.Commit([edit]), session.Reason);
        Assert.Equal(1 - 1 / session.Plan.SampleRate, Assert.Single(ClipEffect.Parse(Assert.Single(model.Project.ClipEffects)).GainPoints!).T);
    }

    [Fact]
    public void ExactKeyframeAndDipCanReachTheEndOfAReorderedStory()
    {
        var project = PlacementModel("story").Project;
        var clip = Assert.Single(project.Edits.Clips);
        var sound = Assert.Single(PlacementModel("sound").Project.ClipEffects);
        var model = new EditorViewModel(project with
        {
            Edits = project.Edits with { Clips = [clip with { Parts = [clip.PlayParts[1], clip.PlayParts[0] with { EndWordId = "w6" }] }] },
            ClipEffects = [sound]
        });
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Source).Items, item => item.Kind == "sound");
        Assert.Equal(session.Plan.Duration, item.EditedIntervals[^1].End);
        var point = TimelineItemDetails.Read(model.Project, scope, item).Points![1];
        Assert.True(session.Commit([new TimelineEdit.MoveGainPoint(item.Id, point.T, null, point.Db, ToItemTime: 1)]), session.Reason);
        Assert.Equal(new GainPoint(1, -12), ClipEffect.Parse(Assert.Single(model.Project.ClipEffects)).GainPoints![1]);
        Assert.Equal("Move volume keyframe", model.UndoActionName);
        model.Undo();
        Assert.False(model.CanUndo);

        var (dip, reason) = TimelineItemEditing.DipVolume(item, "0", "1", "-12");
        Assert.Null(reason);
        Assert.NotNull(dip);
        var dipSession = new TimelineEditSession(model, scope);
        Assert.True(dipSession.Commit([dip]), dipSession.Reason);
        Assert.Equal(new[] { 0, .05, .95, 1 }, ClipEffect.Parse(Assert.Single(model.Project.ClipEffects)).GainPoints!.Select(point => point.T));
        Assert.Equal("Dip volume", model.UndoActionName);
        model.Undo();
        Assert.False(model.CanUndo);
    }

    [Theory]
    [InlineData("sound")]
    [InlineData("music")]
    public void ItemBarDipUsesTheEnvelopeAndUndoesInOneStep(string kind)
    {
        var model = PlacementModel(kind);
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Source).Items, item => item.Kind == kind);
        var (edit, reason) = TimelineItemEditing.DipVolume(item, ".25", ".75", "−12");
        Assert.Null(reason);
        Assert.NotNull(edit);
        Assert.Same(session.Baseline, model.Project);
        Assert.False(model.CanUndo);

        Assert.True(session.Commit([edit]), session.Reason);
        var points = TimelineItemDetails.Read(model.Project, scope, item).Points;
        Assert.NotNull(points);
        Assert.Equal(new[] { .25, .3, .7, .75 }, points.Select(point => point.T));
        Assert.Equal(new[] { -8, -20.4, -23.6, -12 }, points.Select(point => Math.Round(point.Db, 8)));
        Assert.Equal("Dip volume", model.UndoActionName);
        model.Undo();
        Assert.False(model.CanUndo);
        Assert.Equal("Dip volume", model.RedoActionName);
    }

    [Theory]
    [InlineData("NaN", ".75", "-12", "start and end")]
    [InlineData("-.1", ".75", "-12", "start and end")]
    [InlineData(".75", ".75", "-12", "start and end")]
    [InlineData(".75", ".25", "-12", "start and end")]
    [InlineData(".25", "1.01", "-12", "start and end")]
    [InlineData(".25", ".75", "0", "depth")]
    [InlineData(".25", ".75", "-61", "depth")]
    [InlineData(".25", ".75", "Infinity", "depth")]
    public void ItemBarDipRejectsInvalidDraftsWithoutAnEdit(string start, string end, string depth, string expected)
    {
        var model = PlacementModel("sound");
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Edited).Items, item => item.Kind == "sound");

        var (edit, reason) = TimelineItemEditing.DipVolume(item, start, end, depth);

        Assert.Null(edit);
        Assert.Contains(expected, reason);
        Assert.Same(session.Baseline, model.Project);
        Assert.False(model.CanUndo);
    }

    [Fact]
    public void ItemBarDipKeepsTheReducersMinimumRange()
    {
        var model = PlacementModel("sound");
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Edited).Items, item => item.Kind == "sound");
        var (edit, reason) = TimelineItemEditing.DipVolume(item, "0", "0.000001", "-60");
        Assert.Null(reason);
        Assert.NotNull(edit);

        Assert.False(session.Commit([edit]));
        Assert.Equal("Select a longer range inside the item.", session.Reason);
        Assert.Same(session.Baseline, model.Project);
        Assert.False(model.CanUndo);
    }

    [Theory]
    [InlineData(.01, "EarlierFrame")]
    [InlineData(.99, "LaterFrame")]
    public void KeyframeNudgeRefusesPartialFrameAtItemEdge(double time, string key)
    {
        var model = PlacementModel("sound");
        var scope = model.Project.Edits.ActiveClipId;
        var plan = RenderCallerInputs.PlacementPlan(model.Project, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, plan, scope, TimelineAxis.Edited).Items, item => item.Kind == "sound");
        var point = new GainPoint(time, -8);
        var details = TimelineItemDetails.Read(model.Project, scope, item) with { Points = [point] };

        Assert.Null(TimelineItemEditing.GainShortcut(Enum.Parse<TimelineShortcut>(key), item, plan, details, point, 30));
    }

    [Fact]
    public void KeyframeNudgeAllowsFullFrameToExactItemEdge()
    {
        const int sampleRate = 48000;
        const double fps = 30;
        const double start = 28800d / sampleRate;
        const double end = 35200d / sampleRate;
        var project = PlacementModel("sound").Project;
        var sound = JsonNode.Parse(Assert.Single(project.ClipEffects).GetRawText())!;
        sound["start"] = start;
        sound["end"] = end;
        sound["gainPoints"] = new JsonArray(new JsonObject { ["t"] = .1, ["db"] = -8 });
        project = project with { ClipEffects = [JsonSerializer.SerializeToElement(sound)] };
        var scope = project.Edits.ActiveClipId;
        var plan = RenderCallerInputs.PlacementPlan(project, scope);
        var item = Assert.Single(TimelineItems.Layout(project, plan, scope, TimelineAxis.Edited).Items, item => item.Kind == "sound");
        var details = TimelineItemDetails.Read(project, scope, item);
        var point = Assert.Single(details.Points!);
        Assert.Equal(sampleRate, plan.SampleRate);
        Assert.Equal(new TimeRange(start, end), Assert.Single(item.EditedIntervals));
        Assert.True(point.T + 1 / fps > end - start);

        var edit = Assert.IsType<TimelineEdit.MoveGainPoint>(TimelineItemEditing.GainShortcut(TimelineShortcut.LaterFrame,
            item, plan, details, point, fps));

        Assert.Equal(end, edit.ToSource);
    }

    [Fact]
    public void KeyDownLetsTabPassThroughWithoutSelectedItems()
    {
        Assert.Equal(TimelineShortcut.Next, TimelineKeys.Resolve(9, false, false, false));
        Assert.Equal(TimelineShortcut.Previous, TimelineKeys.Resolve(9, false, true, false));
        var items = TimelineControlSource("TimelineView.Items.cs");
        AssertSourceOrder(items, "KeyDown += (_, args) =>", "if (HandleItemKey(shortcut)) args.Handled = true;",
            "private bool HandleItemKey(", "if (selectedItems.Count == 0 || itemLayout is null) return false;",
            "if (shortcut is TimelineShortcut.Next or TimelineShortcut.Previous)");
    }

    [Fact]
    public void TabCyclesKeyframesWithoutAnUndoStep()
    {
        var model = PlacementModel("sound");
        var scope = model.Project.Edits.ActiveClipId;
        var plan = RenderCallerInputs.PlacementPlan(model.Project, scope);
        var item = Assert.Single(TimelineItems.Layout(model.Project, plan, scope, TimelineAxis.Source).Items, item => item.Kind == "sound");
        var details = TimelineItemDetails.Read(model.Project, scope, item);
        var first = TimelineItemEditing.CycleKeyframe(details, null, backwards: false);
        var last = TimelineItemEditing.CycleKeyframe(details, first, backwards: false);
        Assert.Equal(new GainPoint(.25, -8), first);
        Assert.Equal(new GainPoint(.75, -12), last);
        Assert.Equal(first, TimelineItemEditing.CycleKeyframe(details, last, backwards: false));
        Assert.Equal(last, TimelineItemEditing.CycleKeyframe(details, first, backwards: true));
        Assert.False(model.CanUndo);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void EscapeRestoresDragSelectionAndPlayhead(bool overview)
    {
        var model = PlacementModel("story");
        model.Select(2);
        model.Select(0, true);
        model.SetAskClaudeTimeRange((.25, .75));
        var plan = TimelineLayout.Plan(model);
        var story = new TimelineStory(model, plan, new RenderTimeline.Legacy(plan));
        var seek = story.Seek(1.125, !overview);
        model.BeginTimelineSeek(seek);
        var origin = model.CaptureTimelineDrag(story);
        model.Select(3);
        model.BeginTimelineSeek(new(2, null));
        model.SetAskClaudeTimeRange((2, 3));

        model.RestoreTimelineDrag(origin, story, model.BeginTimelineSeek);

        Assert.Equal((0, 2), (model.SelectionStart, model.SelectionEnd));
        Assert.Equal(1.125, model.SourceTime);
        Assert.Equal(seek.Edited, model.TimelineEditedTime);
        Assert.Equal(seek.ShowCutsPosition, model.ShowCutsPlayhead);
        Assert.Equal((.25, .75), model.AskClaudeTimeRange);
        Assert.False(model.CanUndo);
        model.Select(1, true);
        Assert.Equal((1, 2), (model.SelectionStart, model.SelectionEnd));
    }

    [Theory]
    [InlineData("Footage", "FootagePlacement")]
    [InlineData("Motion", "ZoomTiming")]
    [InlineData("Music", "Music")]
    [InlineData("Effect", "Effect")]
    [InlineData("Part", "None")]
    public void ItemTypesRouteToTheExistingEditor(string type, string target)
    {
        Assert.Equal(target, TimelineItemEditing.OpenTarget(Enum.Parse<TimelineItemType>(type)).ToString());
    }

    [Fact]
    public void DoubleClickSelectsAndFocusesTheLabelledFootageOrZoomStartField()
    {
        var view = TimelineControlSource("TimelineView.cs");
        AssertSourceOrder(view, "slider.DoubleTapped += RestoreCut;", "private void RestoreCut(",
            "if (HitItem(args.GetPosition(track)) is { } hit) { OpenItem(hit.Item); args.Handled = true; return; }",
            "if (model is null || model.IsReadOnly || model.Busy) return;");
        AssertSourceOrder(view, "private void Draw()", "RefreshItemBar();");

        var items = TimelineControlSource("TimelineView.Items.cs");
        AssertSourceOrder(items, "private void SetItemSelection(", "selectedItems.AddRange(ids);", "Draw();",
            "private void SelectItem(TimelineItemId id, bool selected, bool extend) => SetItemSelection(", "private void OpenItem(",
            "switch (TimelineItemEditing.OpenTarget(item.Id.Type))", "case TimelineItemEditor.FootagePlacement or TimelineItemEditor.ZoomTiming:",
            "SelectItem(item.Id, true, false);", "itemStartField?.Focus(FocusState.Programmatic);");
        AssertSourceOrder(TimelineControlSource("TimelineView.ItemBar.cs"), "TimelineItemEditing.OpenTarget(single.Id.Type) switch",
            "TimelineItemEditor.FootagePlacement => $\"{TimelineItemEditing.Name(single.Kind)} placement\"", "TimelineItemEditor.ZoomTiming => \"Zoom timing\"",
            "itemStartField = Exact(\"Start\"", "AutomationProperties.SetName(itemStartField, $\"{barName} start in seconds\");");
    }

    [Fact]
    public void ItemBarUsesSeparateKeyframeAndApplyOnlyDipRows()
    {
        var bar = TimelineControlSource("TimelineView.ItemBar.cs");
        Assert.DoesNotContain("ScrollViewer", bar);
        AssertSourceOrder(bar, "itemBar.Children.Add(itemFields);", "itemBar.Children.Add(itemKeyframe);", "itemBar.Children.Add(itemActions);", "itemBar.Children.Add(itemDip);");
        AssertSourceOrder(bar, "private bool RefreshKeyframeFields()", "BarLabel(\"Keyframe\")", "Exact(fields, \"Time\"", "Exact(fields, \"Level\"");
        AssertSourceOrder(bar, "AddCommand(\"Add keyframe\"", "BarButton(\"Dip volume\")", "AddCommand(\"Delete\"");
        AssertSourceOrder(bar, "private void OpenDipVolume(", "BarField(fields, \"Start\"", "BarField(fields, \"End\"", "BarField(fields, \"Depth\", -12",
            "apply.Click +=", "TimelineItemEditing.DipVolume(", "CommitItems(edit)", "cancel.Click += (_, _) => CancelDipVolume();",
            "itemActions.Visibility = Visibility.Collapsed;", "itemDip.Visibility = Visibility.Visible;");
        AssertSourceOrder(bar, "itemDip.LosingFocus +=", "InputState.DescendsFrom(next, itemDip)", "DispatcherQueue.TryEnqueue(", "ResetDipVolume();");
        AssertSourceOrder(TimelineControlSource("TimelineView.Items.cs"), "private void ClearItemSelection()", "ResetDipVolume();", "private void SetItemSelection(");
    }

    private static string TimelineControlSource(string path) =>
        File.ReadAllText(Path.Combine(Path.GetDirectoryName(SharedResources.ResolveRoot())!, "apps/windows/src/VoxClip.WinUI/Controls", path));

    private static void AssertSourceOrder(string source, params string[] markers)
    {
        var offset = 0;
        foreach (var marker in markers)
        {
            var index = source.IndexOf(marker, offset, StringComparison.Ordinal);
            Assert.True(index >= 0, $"Missing or out of order: {marker}");
            offset = index + marker.Length;
        }
    }

    [Theory]
    [InlineData("Split sound")]
    [InlineData("Split all")]
    [InlineData("Duplicate sound")]
    [InlineData("Delete sound")]
    [InlineData("Nudge sound")]
    [InlineData("Add volume keyframe")]
    [InlineData("Remove volume keyframe")]
    [InlineData("Change ducking")]
    [InlineData("Loop music")]
    [InlineData("Trim music")]
    [InlineData("Move part")]
    [InlineData("Trim part 1")]
    public void TimelineActionsAreNamedAndAtomic(string name)
    {
        var model = PlacementModel(name switch { "Change ducking" or "Loop music" => "music", "Trim music" => "nonloop", "Move part" or "Trim part 1" => "story", _ => "sound" });
        var scope = model.Project.Edits.ActiveClipId;
        var session = new TimelineEditSession(model, scope);
        var sound = new TimelineItemId(TimelineItemType.Effect, "sound");
        var music = new TimelineItemId(TimelineItemType.Music, "music");
        var part = new TimelineItemId(TimelineItemType.Part, "first");
        if (name == "Trim music")
        {
            var track = Assert.Single(model.Project.Music);
            var segment = Assert.Single(track.Segments!);
            model = new EditorViewModel(model.Project with { Music = [track with { Segments = [segment with { Loop = true }] }] });
            session = new(model, scope);
            var layout = TimelineItems.Layout(model.Project, session.Plan, scope, TimelineAxis.Source);
            var item = Assert.Single(layout.Items, item => item.Id == music);
            var details = TimelineItemDetails.Read(model.Project, scope, item);
            var extend = TimelineItemEditing.Build(TimelineItemGesture.End, item, details, [music], layout, session.Plan,
                TimelineAxis.Source, model.Words, 1, 0, 4, .08, false);
            Assert.Equal("∞ 1 loop · 2.0 s", extend.Readout);
            Assert.True(session.Commit(extend.Edits), session.Reason);
            Assert.Equal(2, Assert.Single(Assert.Single(model.Project.Music).Segments!).LengthSeconds);
        }
        else
        {
            TimelineEdit command = name switch
            {
                "Split sound" => new TimelineEdit.Split([sound], 2.5),
                "Split all" => new TimelineEdit.SplitAll(2.5),
                "Duplicate sound" => new TimelineEdit.Duplicate([sound]),
                "Delete sound" => new TimelineEdit.Delete([sound]),
                "Nudge sound" => new TimelineEdit.Nudge([sound], TimelineNudge.Words, 1),
                "Add volume keyframe" => new TimelineEdit.AddGainPoint(sound, 2.5, -10),
                "Remove volume keyframe" => new TimelineEdit.RemoveGainPoint(sound, .25),
                "Change ducking" => new TimelineEdit.SetDuck("music-main", -18),
                "Loop music" => new TimelineEdit.SetLoop(music, false),
                "Move part" => new TimelineEdit.Move([part], 4),
                "Trim part 1" => new TimelineEdit.Trim(part, TimelineEdge.End, 2),
                _ => throw new ArgumentOutOfRangeException(nameof(name))
            };
            Assert.True(session.Commit([command]), session.Reason);
        }
        Assert.Equal(name, model.UndoActionName);
        model.Undo();
        Assert.False(model.CanUndo);
        Assert.Equal(name, model.RedoActionName);
    }

    [Fact]
    public void EscapeDiscardsPreviewAndRefusalDoesNotReplayEarlierMotion()
    {
        var model = PlacementModel("story");
        var session = new TimelineEditSession(model, model.Project.Edits.ActiveClipId);
        var title = new TimelineItemId(TimelineItemType.Effect, "title");
        Assert.True(session.Preview([new TimelineEdit.Move([title], 1)]), session.Reason);
        Assert.NotSame(model.Project, session.PreviewProject);
        Assert.False(session.Preview([new TimelineEdit.Move([title], 3.5)]));
        Assert.Equal("Place it inside one part.", session.Reason);
        Assert.False(session.Commit());
        Assert.True(session.Preview([new TimelineEdit.Move([title], 1)]));
        Assert.Equal(TimelineShortcut.Escape, TimelineKeys.Resolve(27, false, false, false));
        session.Cancel();
        Assert.Same(session.Baseline, session.PreviewProject);
        Assert.Same(session.Baseline, model.Project);
        Assert.False(session.Commit());
        Assert.False(model.CanUndo);
    }

    private static EditorViewModel PlacementModel(string basis)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/timeline-edits/edit-cases.json"));
        return new(ProjectSerialization.Deserialize(fixture!["bases"]![basis]!.ToJsonString()));
    }

    [Fact]
    public void TrimHandlesStepOneWordAndNeverInvert()
    {
        Assert.Equal((3, 9), TimelineLayout.Trim(3, 8, 9, 20, false));
        Assert.Equal((8, 8), TimelineLayout.Trim(3, 8, 19, 20, true));
        Assert.Equal((3, 3), TimelineLayout.Trim(3, 8, -20, 20, false));
    }

    [Fact]
    public void WaveformCombinesFiveNativeBucketsAsRms()
    {
        var result = Waveform.Rms50(new(48000, 0.01, [0, 0, 0, 0, 1, 0.5f, 0.5f]));
        Assert.Equal(2, result.Count);
        Assert.Equal(Math.Sqrt(0.2), result[0], 6);
        Assert.Equal(0.5, result[1]);
        Assert.Empty(Waveform.Rms50(new(48000, 0.01, [])));
        Assert.Throws<ArgumentException>(() => Waveform.Rms50(new(48000, 0.05, [1])));
    }

    [Fact]
    public async Task WaveformReusesNativeCacheAcrossInstancesWithoutDecodingAgain()
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-waveform-" + Guid.NewGuid().ToString("N"));
        var extractor = new Extractor();
        var media = new MediaInfo("source.mp4", 1, null, new(48000, 2), new(1920, 1080), null, null, false, 0, 0, 0);
        var key = new string('a', 64);
        try
        {
            var service = new Waveform(extractor, root);
            var levels = await service.GetAsync(media, key, CancellationToken.None);
            Assert.Same(levels, await service.GetAsync(media, key, CancellationToken.None));
            Assert.Equal(levels, await new Waveform(extractor, root).GetAsync(media, key, CancellationToken.None));
            var envelope = Assert.IsType<AudioEnvelope>(await service.GetEnvelopeAsync(media, key, CancellationToken.None));
            Assert.Equal(0.01, envelope.FrameSeconds);
            Assert.Equal(48000, envelope.SampleRate);
            Assert.Equal(10, envelope.Rms.Count);
            Assert.Equal(levels, Waveform.Rms50(envelope));
            Assert.Same(envelope, await service.GetEnvelopeAsync(media, key, CancellationToken.None));
            Assert.Equal(1, extractor.Calls);
            Assert.Empty(await service.GetAsync(media with { Audio = null }, key, CancellationToken.None));
            Assert.Null(await service.GetEnvelopeAsync(media with { Audio = null }, key, CancellationToken.None));
            using var cancelled = new CancellationTokenSource(); cancelled.Cancel();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => service.GetAsync(media, key, cancelled.Token));
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
    }

    [Theory]
    [InlineData(0, 28, 32, 20, 20)]
    [InlineData(1, 36, 44, 24, 24)]
    [InlineData(2, 52, 64, 28, 28)]
    public void EightTracksStackInScreenOrder(int size, double video, double audio, double caption, double effects)
    {
        var geometry = TimelineLayout.Tracks(size, new Dictionary<TimelineLane, int> { [TimelineLane.B1] = 2 });
        Assert.Equal(video, geometry.VideoHeight); Assert.Equal(audio, geometry.AudioHeight);
        Assert.Equal(caption, geometry.CaptionHeight); Assert.Equal(effects, geometry.EffectsHeight);
        Assert.Equal(47, geometry.CaptionTop);
        Assert.Equal(2 * caption, geometry.LaneHeight(TimelineLane.B1));
        var lanes = Enum.GetValues<TimelineLane>();
        Assert.Equal(8, lanes.Length);
        for (var index = 1; index < lanes.Length; index++)
            Assert.Equal(geometry.Top(lanes[index - 1]) + geometry.LaneHeight(lanes[index - 1]) + 1, geometry.Top(lanes[index]));
        Assert.True(geometry.Height > geometry.MusicTop + geometry.MusicHeight);
        Assert.Equal(44, TimelineLayout.Tracks(2).MusicHeight);
    }

    [Fact]
    public void ZoomPreservesThePointerTimeAndPanNeverEscapesTheTake()
    {
        var original = new TimelineWindow(10, 30);
        var zoomed = TimelineLayout.Zoom(original, 100, 2, .25);
        Assert.Equal(10, zoomed.Duration);
        Assert.Equal(original.Time(25, 100), zoomed.Time(25, 100), 10);
        Assert.Equal(new TimelineWindow(0, 10), TimelineLayout.Clamp(new(-20, -10), 100));
        Assert.Equal(new TimelineWindow(90, 100), TimelineLayout.Clamp(new(110, 120), 100));
        Assert.Equal(new TimelineWindow(0, 100), TimelineLayout.Clamp(new(0, 1000), 100));
        Assert.True(double.IsFinite(TimelineLayout.Clamp(new(double.NaN, double.PositiveInfinity), double.NaN).Duration));
    }

    [Fact]
    public void WaveformQueriesRetainPeaksRmsAndRealSilence()
    {
        var waveform = TimelineWaveform.Create([0, .3f, .4f, 0], .01, TestContext.Current.CancellationToken);
        var amplitude = waveform.Query(.01, .03);
        Assert.Equal(.4, amplitude.Peak, 6);
        Assert.Equal(Math.Sqrt((.09 + .16) / 2), amplitude.Rms, 6);
        Assert.Equal(default, waveform.Query(0, .01));
        Assert.Equal(default, waveform.Query(5, 6));
        Assert.Equal(default, waveform.Query(double.NaN, 1));
        Assert.Equal(default, TimelineWaveform.Create([float.NaN, float.PositiveInfinity, -1, .001f], ct: TestContext.Current.CancellationToken).Query(0, 1));
        using var cancelled = new CancellationTokenSource(); cancelled.Cancel();
        Assert.Throws<OperationCanceledException>(() => TimelineWaveform.Create([], .05, cancelled.Token));
        Assert.Throws<ArgumentOutOfRangeException>(() => TimelineWaveform.Create([], 0, TestContext.Current.CancellationToken));
    }

    [Fact]
    public void MediaTilesRippleCutsAndGhostOnlyTheExactRemovedSourceRange()
    {
        var cache = new TimelineTileCache();
        var waveform = TimelineWaveform.Create(Enumerable.Repeat(.4f, 200).ToArray(), ct: TestContext.Current.CancellationToken);
        var plan = TilePlan();
        var source = cache.Get(plan, waveform, new(0, 10), 1000, false);
        var edited = cache.Get(plan, waveform, new(0, 8), 1000, true);
        Assert.Equal(new TimelineMark(200, 0, 200, 30), Assert.Single(source.Gaps));
        Assert.NotEmpty(source.GhostPeaks);
        Assert.All(source.GhostPeaks, mark => Assert.True(mark.X >= 200 && mark.X + mark.Width <= 400));
        Assert.Empty(edited.Gaps); Assert.Empty(edited.GhostPeaks);
        Assert.Equal(248, Assert.Single(edited.Seams).X); // 2 epx coral, ending at the cut (issue #136).
        Assert.Equal(2, edited.Video.Length);
        Assert.Equal(edited.Video[0].X + edited.Video[0].Width, edited.Video[1].X);
        Assert.NotEmpty(edited.Core);
        var silence = cache.Get(plan, TimelineWaveform.Create(new float[200], ct: TestContext.Current.CancellationToken), new(0, 8), 1000, true);
        Assert.Empty(silence.Peaks); Assert.Empty(silence.Core);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void CachedMediaMarksCreateSingleOwnerGeometryForEveryNativePath(bool edited)
    {
        var cache = new TimelineTileCache();
        var plan = TilePlan();
        var tile = cache.Get(plan, null, new(0, 10), 1000, edited);
        var geometry = new TimelineMediaGeometry<OwnedGeometry>(tile, (marks, rounded) => new(marks, rounded));
        var paths = geometry.Paths.Append(geometry.VideoSeams).ToArray();
        Assert.Equal(11, paths.Length);
        for (var index = 0; index < paths.Length; index++)
        {
            var owner = new object();
            paths[index].Attach(owner);
            paths[index].Attach(owner); // Redrawing into the same retained path is safe.
        }
        Assert.Equal(11, paths.Distinct().Count());
        foreach (var index in new[] { 0, 7, 8, 9 })
        {
            Assert.Same(tile.Video, geometry.Paths[index].Marks);
            Assert.True(geometry.Paths[index].Rounded);
        }
        Assert.Same(tile.Seams, geometry.Paths[6].Marks);
        Assert.Same(tile.Seams, geometry.VideoSeams.Marks);
        Assert.False(geometry.VideoSeams.Rounded);
        Assert.Same(tile, cache.Get(plan, null, new(0, 10), 1000, edited));
    }

    [Fact]
    public void TimelineLayersDoNotShareTheirNativeClipGeometry()
    {
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        var source = File.ReadAllText(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Controls/TimelineView.cs"));
        Assert.Matches(@"canvas\.Clip\s*=\s*new RectangleGeometry", source);
        Assert.Matches(@"handles\.Clip\s*=\s*new RectangleGeometry", source);
        Assert.DoesNotMatch(@"(?:canvas|handles)\.Clip\s*=\s*(?:canvas|handles)\.Clip", source);
    }

    [Fact]
    public void RetainedMediaIncludesRoomToneBetweenWordsAndCachesOnlyEightViewports()
    {
        var cache = new TimelineTileCache();
        var plan = new EditPlan(1000, 10000, [], [new(0, 10000)], 10000, []);
        var waveform = TimelineWaveform.Create(Enumerable.Repeat(.4f, 200).ToArray(), ct: TestContext.Current.CancellationToken);
        var first = cache.Get(plan, waveform, new(0, 10), 800, true);
        Assert.Equal(800, Assert.Single(first.Video).Width);
        Assert.NotEmpty(first.Peaks);
        for (var index = 0; index < 32; index++) Assert.Same(first, cache.Get(plan, waveform, new(0, 10), 800, true));
        Assert.Equal(1, cache.Builds);
        for (var index = 0; index < 32; index++) cache.Get(plan, waveform, new(index / 10.0, index / 10.0 + 1), 800, true);
        Assert.Equal(TimelineTileCache.Capacity, cache.Count);
        var changed = plan with { };
        Assert.NotSame(first, cache.Get(changed, waveform, new(0, 10), 800, true));
        Assert.Equal(1, cache.Count);
    }

    [Fact]
    public void FilmstripIsBoundedAndNeverSamplesACutOrBeyondAPiece()
    {
        var pieces = new TimelinePieces(new RenderTimeline.Legacy(TilePlan()));
        var slots = new TimelineThumbnailSlot[TimelineFilmstrip.Limit];
        foreach (var axis in new[] { TimelineAxis.Edited, TimelineAxis.Source })
        {
            var count = TimelineFilmstrip.Fill(slots, pieces, new(0, axis == TimelineAxis.Edited ? 8 : 10), 4000, axis);
            Assert.InRange(count, 1, TimelineFilmstrip.Limit);
            Assert.All(slots.Take(count), slot =>
            {
                Assert.True(slot.Width > 0 && slot.X >= 0 && slot.X + slot.Width <= 4000);
                Assert.True(slot.SourceTime >= 0 && slot.SourceTime < 10 && (slot.SourceTime < 2 || slot.SourceTime >= 4));
            });
        }
        var thin = new TimelinePieces([new(new(4.021, 4.022), new(0, .001))]);
        var thinCount = TimelineFilmstrip.Fill(slots, thin, new(0, .001), 100, TimelineAxis.Edited);
        Assert.InRange(thinCount, 1, TimelineFilmstrip.Limit);
        Assert.All(slots.Take(thinCount), slot => Assert.True(slot.SourceTime >= 4.021 && slot.SourceTime < 4.022));
        var synthetic = new TimelinePieces([new(new(0, 2), new(0, 2), TimelinePieceKind.Ai), new(new(5, 7), new(2, 4))]);
        var syntheticCount = TimelineFilmstrip.Fill(slots, synthetic, new(0, 4), 1000, TimelineAxis.Edited);
        Assert.True(syntheticCount > 0);
        Assert.All(slots.Take(syntheticCount), slot => Assert.True(slot.SourceTime >= 5 && slot.SourceTime < 7));
    }

    [Theory]
    [InlineData("one two three", 23, "")]
    [InlineData("one two three", 24, "one")]
    [InlineData("one two three", 40, "one …")]
    [InlineData("one two three", 100, "one two three")]
    [InlineData("unbreakable words", 24, "")]
    public void CaptionLabelsFitWholeWordsRatherThanClipping(string text, double width, string expected)
        => Assert.Equal(expected, TimelineLayout.FitWords(text, width, candidate => candidate.Length * 5));

    [Fact]
    public void TrimRefusesUnavailableMediaBusyStateAndInvalidIndices()
    {
        var project = Fixture();
        var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [], ActiveClipId = null, CutWordIds = [], CutPauseIds = [] } });
        model.Select(0); model.Select(3, true); var id = model.MakeClip()!;
        var before = model.Clips.Single(clip => clip.Id == id).Clip;
        Assert.False(TimelineLayout.CommitTrim(model, id, -1, 3));
        Assert.False(TimelineLayout.CommitTrim(model, id, 0, model.Words.Count));
        model.Busy = true; Assert.False(TimelineLayout.CommitTrim(model, id, 0, 4)); model.Busy = false;
        model.SetMediaUnavailable(true); Assert.False(TimelineLayout.CommitTrim(model, id, 0, 4));
        Assert.Equal(before, model.Clips.Single(clip => clip.Id == id).Clip);
    }

    [Fact]
    public void ClocksReuseSharedSmpteStringsWithoutPerTickFormatting()
    {
        var model = new EditorViewModel(Fixture());
        var viewport = new TimelineViewportState(); viewport.Reset(model);
        var plan = TimelineLayout.Plan(model); viewport.Prepare(plan);
        var second = Math.Min(2, (int)Math.Floor(plan.Duration));
        var expected = SMPTETimecode.String(second + .5, viewport.FrameRate);
        Assert.Equal(expected, viewport.DimClock(second + .5) + viewport.Clock(second + .5) + viewport.Frames(second + .5));
        var boundary = .999999999;
        Assert.Equal(SMPTETimecode.String(boundary, viewport.FrameRate), viewport.DimClock(boundary) + viewport.Clock(boundary) + viewport.Frames(boundary));
        var clock = viewport.Clock(second + .1);
        for (var index = 0; index < 64; index++)
        { viewport.Prepare(plan); Assert.Same(clock, viewport.Clock(second + .9)); }
    }

    [Fact]
    public async Task TimelineFrameCacheRetainsItsLeaseUntilTheImageRetires()
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-timeline-cache-" + Guid.NewGuid().ToString("N"));
        var key = new string('b', 64); var reads = 0;
        var service = new Thumbnails(root, timelineRead: (_, _, _, _) => { reads++; return Task.FromResult(new byte[] { 1, 2, 3 }); });
        try
        {
            var first = Assert.IsType<Thumbnails.FrameLease>(await service.GetTimelineAsync(key, "unused.mp4", 4.021, 90, CancellationToken.None));
            Assert.True(CacheKeyRegistry.Shared(root).IsLeased(key));
            var second = Assert.IsType<Thumbnails.FrameLease>(await service.GetTimelineAsync(key, "unused.mp4", 4.021, 450, CancellationToken.None));
            Assert.Equal(first.Path, second.Path); Assert.Equal(1, reads);
            first.Dispose(); Assert.True(CacheKeyRegistry.Shared(root).IsLeased(key));
            second.Dispose(); second.Dispose(); Assert.False(CacheKeyRegistry.Shared(root).IsLeased(key));
            Assert.Null(service.TimelinePathFor("../escape", 1, 0));
            Assert.Null(service.TimelinePathFor(key, double.NaN, 0));
            Assert.Null(service.TimelinePathFor(key, -1, 0));
            Assert.Empty(Directory.EnumerateFiles(root, "*.tmp", SearchOption.AllDirectories));
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
    }

    [Fact]
    public async Task TimelineFrameCancellationDiscardsALateDecoderWithoutPublishingOrLeakingALease()
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-timeline-cancel-" + Guid.NewGuid().ToString("N"));
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        var key = new string('c', 64);
        var service = new Thumbnails(root, timelineRead: (_, _, _, _) => { entered.SetResult(); return resume.Task; });
        using var cancelled = new CancellationTokenSource();
        try
        {
            var pending = service.GetTimelineAsync(key, "unused.mp4", 1, 0, cancelled.Token);
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.True(CacheKeyRegistry.Shared(root).IsLeased(key));
            cancelled.Cancel(); resume.SetResult([1, 2, 3]);
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => pending);
            Assert.False(CacheKeyRegistry.Shared(root).IsLeased(key));
            Assert.False(File.Exists(service.TimelinePathFor(key, 1, 0)));
            Assert.Empty(Directory.EnumerateFiles(root, "*.tmp", SearchOption.AllDirectories));
        }
        finally { resume.TrySetResult([]); if (Directory.Exists(root)) Directory.Delete(root, true); }
    }

    [Fact]
    public async Task TimelineDecodesNeverExceedTwoAndQueuedRequestsHoldNoLease()
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-timeline-bound-" + Guid.NewGuid().ToString("N"));
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var active = 0; var maximum = 0; var reads = 0;
        var service = new Thumbnails(root, timelineRead: async (_, _, _, _) =>
        {
            var current = Interlocked.Increment(ref active);
            int observed;
            do { observed = Volatile.Read(ref maximum); }
            while (current > observed && Interlocked.CompareExchange(ref maximum, current, observed) != observed);
            if (Interlocked.Increment(ref reads) == 2) entered.TrySetResult();
            try { await release.Task; return new byte[] { 1, 2, 3 }; }
            finally { Interlocked.Decrement(ref active); }
        });
        var keys = Enumerable.Range(0, 6).Select(index => new string((char)('a' + index), 64)).ToArray();
        var tasks = keys.Select((key, index) => service.GetTimelineAsync(key, "unused.mp4", index, 0, CancellationToken.None)).ToArray();
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.Equal(2, Volatile.Read(ref reads));
            Assert.Equal(2, CacheKeyRegistry.Shared(root).LeasedKeys.Count);
            release.TrySetResult();
            var leases = await Task.WhenAll(tasks);
            Assert.Equal(2, maximum);
            foreach (var lease in leases) Assert.IsType<Thumbnails.FrameLease>(lease).Dispose();
            Assert.Empty(CacheKeyRegistry.Shared(root).LeasedKeys);
        }
        finally
        {
            release.TrySetResult();
            foreach (var task in tasks)
                try { (await task)?.Dispose(); } catch (Exception) { }
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
    }

    private sealed class OwnedGeometry(TimelineMark[] marks, bool rounded)
    {
        internal TimelineMark[] Marks { get; } = marks;
        internal bool Rounded { get; } = rounded;
        private object? owner;
        internal void Attach(object visual)
        {
            if (owner is not null && !ReferenceEquals(owner, visual))
                throw new InvalidOperationException("Native geometry already belongs to another visual.");
            owner = visual;
        }
    }

    private static EditPlan TilePlan() => new(1000, 10000, [new(2000, 4000)], [new(0, 2000), new(4000, 10000)], 8000, []);
    private static TimedWord Word(int index, string text) => new($"w{index}", text, WordKind.Word, index, index + 0.8, null, null, null, null, TimingSource.Native);
    private static Project Fixture()
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var file = Path.Combine(directory.FullName, "shared", "fixtures", "projects", "clip-from-long-take.voxclip");
            if (File.Exists(file)) return ProjectSerialization.Deserialize(File.ReadAllText(file));
        }
        throw new FileNotFoundException("Shared project fixture not found.");
    }

    private sealed class Extractor : IAudioExtractor
    {
        internal int Calls;
        public async Task<AudioExtractionResult> ExtractAsync(AudioExtractionRequest request, IProgress<MediaProgress>? progress, CancellationToken ct)
        {
            Calls++;
            Directory.CreateDirectory(request.CacheDirectory);
            var bytes = Enumerable.Repeat(0.5f, 10).SelectMany(BitConverter.GetBytes).ToArray();
            await File.WriteAllBytesAsync(Path.Combine(request.CacheDirectory, "envelope-10ms.f32"), bytes, ct);
            return new(new("unused.wav", 1600, 0.1, 0, 0), new(48000, 0.01, Enumerable.Repeat(0.5f, 10).ToArray()));
        }
    }
}
#endif
