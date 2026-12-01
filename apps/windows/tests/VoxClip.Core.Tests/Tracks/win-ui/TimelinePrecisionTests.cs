#if WIN_UI_TESTS
using System.Text.RegularExpressions;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>Issue #41 step 1 on Windows: frame and word-boundary steps, the exact range, I and O, the edit bar's range actions and
/// A1's word ticks. Twin of the Mac TimelinePrecisionTests, on the same 60-second, 30 fps take.</summary>
public sealed class TimelinePrecisionTests
{
    private const double Frame = 1.0 / 30;

    // MARK: Frame and word-boundary steps

    [Fact]
    public void CommaAndPeriodStepThePlayheadOneFrameWithNothingSelected()
    {
        var model = Model();
        Assert.Equal(30, model.TimelineFrameRate);
        Assert.Equal(TimelineShortcut.LaterFrame, TimelineKeys.Resolve(190, false, false, false));
        Assert.Equal(TimelineShortcut.EarlierWord, TimelineKeys.Resolve(188, false, true, false));
        var later = TimelinePrecision.FrameStep(12, model.TimelineFrameRate, 1);
        Assert.Equal(12 + Frame, later, 9);
        var back = TimelinePrecision.FrameStep(TimelinePrecision.FrameStep(later, 30, -1), 30, -1);
        Assert.Equal(12 - Frame, back, 9);
        // A playhead between frames steps onto the grid.
        Assert.Equal(361.0 / 30, TimelinePrecision.FrameStep(12.01, 30, 1), 9);
        Assert.Equal(12, TimelinePrecision.FrameStep(12.01, 30, -1), 9);
        Assert.Equal(29.97, new EditorViewModel(Fixture()).TimelineFrameRate);
    }

    [Fact]
    public void AHeldKeyStepsOnFromTheLastTargetUntilThePlayheadLeavesIt()
    {
        (double From, double To) last = (12, 12 + Frame);
        // The seek has not landed: the playhead still reads where the step began.
        Assert.Equal(12 + Frame, TimelinePrecision.StepOrigin(12, 30, last), 9);
        // It landed on a decoded frame time a little before the grid: the next step still starts from the target.
        Assert.Equal(12 + Frame, TimelinePrecision.StepOrigin(12 + Frame - 1e-4, 30, last), 9);
        Assert.Equal(12 + 2 * Frame, TimelinePrecision.FrameStep(TimelinePrecision.StepOrigin(12 + Frame - 1e-4, 30, last), 30, 1), 9);
        // A click elsewhere starts from the playhead.
        Assert.Equal(20, TimelinePrecision.StepOrigin(20, 30, last));
        Assert.Equal(20, TimelinePrecision.StepOrigin(20, 30, null));
    }

    [Fact]
    public void ShiftCommaAndPeriodJumpToWordBoundariesAndSkipFoldedWordsOnEdited()
    {
        var model = Model();
        static double Same(double time) => time;
        Assert.Equal(12.8, model.TimelineWordBoundary(12.5, 1, Same, false));
        Assert.Equal(13, model.TimelineWordBoundary(12.8, 1, Same, false));
        Assert.Equal(12.8, model.TimelineWordBoundary(13, -1, Same, false));
        var plan = TimelineLayout.Plan(model);
        var first = model.TimelineWordBoundary(13, 1, plan.MapTime, true);
        Assert.Equal(13.8, first);
        Assert.Equal(16, model.TimelineWordBoundary(first!.Value, 1, plan.MapTime, true));
        Assert.Null(model.TimelineWordBoundary(29.8, 1, Same, false));
        Assert.False(model.CanUndo);
    }

    [Fact]
    public async Task AnExactEditedSeekInAStoryGoesToTheEditedTimeWherePartsTouchInReverse()
    {
        // Words 25–29 play first, then words 20–24: part 2 ends on the source sample part 1 starts on, so the story's end, mapped
        // to source and back, lands on its start.
        var (model, plan, timeline) = TouchingReverseStory();
        // The story runs on the preview's timeline, which the preview handed it.
        var story = new TimelineStory(model, plan, timeline);
        var end = story.Duration(true);
        var pieces = new TimelinePieces(timeline).Pieces;
        Assert.Equal(pieces[0].Source.Start, pieces[^1].Source.End, 9);
        Assert.Equal(0, timeline.MapTime(story.SourceAt(end, true)), 9);

        // End, a frame step or scrub past the end, and the slider at its end seek to the story's end, and the playhead stays there.
        foreach (var position in new[] { end, end + Frame, 1e6 })
        {
            var seek = story.Seek(position, true);
            Assert.Equal(end, Assert.NotNull(seek.Edited), 9);
            Assert.Equal(pieces[^1].Source.End, seek.Source, 9);
            Assert.Equal(end, story.Playhead(seek.Source, true, seek.Edited), 9);
        }
        // Home is the same source sample, at the start.
        var home = story.Seek(-1, true);
        Assert.Equal(0, Assert.NotNull(home.Edited), 9);
        Assert.Equal(0, story.Playhead(home.Source, true, home.Edited), 9);
        // Inside a part the edited time and the source agree; an edited time that no longer plays the source is ignored.
        var inside = story.Seek(1.5, true);
        Assert.Equal(timeline.SourceTime(1.5), inside.Source, 9);
        Assert.Equal(1.5, story.Playhead(inside.Source, true, inside.Edited), 9);
        Assert.Equal(story.Display(inside.Source, true), story.Playhead(inside.Source, true, end), 9);
        // Show cuts seeks to the source there, with the edited time where it plays in the part shown there.
        var open = story.Seek(1.5, false);
        Assert.Equal(story.SourceAt(1.5, false), open.Source, 9);
        Assert.Equal(1.5, Assert.NotNull(open.Edited), 9);
        // Steps start from the playhead where it stands: ⇧, at the end goes to the last word's end, not nowhere from 0.
        double Shown(double time) => story.Display(time, true);
        Assert.Null(model.TimelineWordBoundary(pieces[^1].Source.End, -1, Shown, true));
        Assert.Equal(model.Words[model.Index("t24")].End, model.TimelineWordBoundary(pieces[^1].Source.End, -1, Shown, true, end));
        // The drawn playhead and its readout follow the edited time.
        var viewport = new TimelineViewportState();
        viewport.Reset(model);
        viewport.Prepare(plan);
        var frame = new TimelineFrame();
        frame.ComputePlayhead(viewport, plan, new TimelineWindow(0, end), 1000, pieces[^1].Source.End, true, story, end);
        Assert.Equal(end, frame.Playhead.Value, 9);
        Assert.True(frame.PlayheadLeft > 990);

        // The timeline seeks there on the Edited axis (Home and End, frame steps, the slider and an exact scrub), and the page seeks
        // the preview to that edited time and draws the playhead from the preview's edited time, never from the source mapped back.
        var view = File.ReadAllText(Path.Combine(AppRoot, "Controls", "TimelineView.cs"));
        var items = File.ReadAllText(Path.Combine(AppRoot, "Controls", "TimelineView.Items.cs"));
        Assert.Contains("if (!SeekStoryBoundary(args.Key == VirtualKey.End)) SeekDisplay(args.Key == VirtualKey.Home ? view.Start : view.End);", view, StringComparison.Ordinal);
        Assert.Contains("slider.Set = SeekDisplay;", view, StringComparison.Ordinal);
        Assert.Contains("SeekDisplay(next);", items, StringComparison.Ordinal);
        Assert.Contains("var from = DisplayedPlayhead;", items, StringComparison.Ordinal);
        Assert.Contains("origin == from ? DisplayedPlayhead : null", items, StringComparison.Ordinal);
        Assert.DoesNotContain("ToDisplay(model.SourceTime)", items, StringComparison.Ordinal);
        // Only SeekDisplay itself seeks by the source shown, off a story.
        Assert.Single(Regex.Matches(view + items, Regex.Escape("Seek(FromDisplay(")));
        Assert.Contains("if (story is null) { Seek(FromDisplay(displayed)); return; }", view, StringComparison.Ordinal);
        Assert.Contains("else SeekDisplay(displayed);", view, StringComparison.Ordinal);
        var page = File.ReadAllText(Path.Combine(AppRoot, "Pages", "EditorPage.xaml.cs"));
        Assert.Contains("SeekSourceAsync(seek)", page, StringComparison.Ordinal);
        Assert.Contains("TrySetPreviewPosition(sourceTime, position.EditedTime)", page, StringComparison.Ordinal);
        var seekStart = page.IndexOf("private Task SeekSourceAsync(TimelineSeek seek)", StringComparison.Ordinal);
        var coreStart = page.IndexOf("private async Task<double?> SeekSourceCoreAsync(TimelineSeek seek,", StringComparison.Ordinal);
        Assert.True(seekStart >= 0 && coreStart > seekStart);
        Assert.Contains("SeekSourceCoreAsync(seek, token)", page[seekStart..coreStart], StringComparison.Ordinal);
        var coreEnd = page.IndexOf("\n    private ", coreStart + 1, StringComparison.Ordinal);
        Assert.True(coreEnd > coreStart);
        var seekCore = page[coreStart..coreEnd];
        Assert.Contains("var (source, edited, showCutsPosition) = seek;", seekCore, StringComparison.Ordinal);
        Assert.Contains("await ViewModel.SeekPreviewAsync(source, edited,", seekCore, StringComparison.Ordinal);

        var preview = new ClipSemanticsTests.SeekPreview();
        var snapshot = new ComposeSnapshot(MediaInfo.FromReference(model.Project.Media.Source), plan, null, new(new(320, 180), 30, 500_000));
        await model.SeekPreviewAsync(story.SourceAt(end, true), end + Frame, () => preview,
            _ => Task.FromResult(snapshot), () => null, TestContext.Current.CancellationToken);
        var command = Assert.Single(preview.Seeks);
        Assert.Equal(end, command.Time, 9);
        Assert.True(command.Exact);
    }

    [Fact]
    public void HomeAndEndInAStoryGoToTheOutputEndsOnBothAxes()
    {
        // Words 25–29 play first, then words 20–24, touching at one source sample: the story's end is the sample part 1 starts on.
        var (model, plan, timeline) = TouchingReverseStory();
        var story = new TimelineStory(model, plan, timeline);
        var pieces = new TimelinePieces(timeline).Pieces;
        var openEnd = story.Duration(false);
        // Show cuts draws that sample at part 1's start, and the source clock seeks it to the story's start, so a click at Show cuts'
        // far right (or past it), or a frame step there, goes where End goes.
        Assert.Equal(0, story.Display(pieces[^1].Source.End, false), 9);
        Assert.Equal(0, timeline.MapTime(story.SourceAt(openEnd, false)), 9);
        foreach (var position in new[] { openEnd, openEnd + Frame })
        {
            var seek = story.Seek(position, false);
            Assert.Equal(story.Boundary(true), (seek.Source, Assert.NotNull(seek.Edited)));
            Assert.Equal(timeline.Duration, story.PreviewSeekTime(seek), 9);
            Assert.Equal(openEnd, story.Playhead(seek.Source, false, seek.Edited), 9);
        }
        // Go to Out went by source: the take's end lands at the end of part 1, the latest source, mid-story. Go to In's source 0 drew
        // the playhead at part 2, the earliest source, while the preview went to 0.
        Assert.InRange(timeline.MapTime(model.ProjectClockDuration), Frame, timeline.Duration - Frame);
        Assert.InRange(story.Display(0, true), Frame, timeline.Duration - Frame);

        foreach (var closesCuts in new[] { true, false })
        {
            var end = story.Boundary(true);
            Assert.Equal(pieces[^1].Source.End, end.Source, 9);
            Assert.Equal(timeline.Duration, PageSeek(timeline, end), 9);
            Assert.Equal(closesCuts ? story.Duration(true) : openEnd, story.Playhead(end.Source, closesCuts, end.Edited), 9);
            // The preview's edited time at the end keeps the playhead there while it plays.
            Assert.Equal(closesCuts ? story.Duration(true) : openEnd, story.Playhead(end.Source, closesCuts, timeline.Duration), 9);
            var home = story.Boundary(false);
            Assert.Equal(0, PageSeek(timeline, home), 9);
            Assert.Equal(0, story.Playhead(home.Source, closesCuts, home.Edited), 9);
        }
        // A drawn Show cuts playhead at the end, not at 0.
        var viewport = new TimelineViewportState();
        viewport.Reset(model);
        viewport.Prepare(plan);
        var frame = new TimelineFrame();
        frame.ComputePlayhead(viewport, plan, new TimelineWindow(0, openEnd), 1000, pieces[^1].Source.End, false, story, story.Boundary(true).Edited);
        Assert.Equal(openEnd, frame.Playhead.Value, 9);

        // Home and End and Go to In and Go to Out seek a story's ends on either axis; off a story they keep their source seeks.
        var view = File.ReadAllText(Path.Combine(AppRoot, "Controls", "TimelineView.cs"));
        Assert.Contains("if (!SeekStoryBoundary(args.Key == VirtualKey.End)) SeekDisplay(", view, StringComparison.Ordinal);
        Assert.Contains("\"Go to In\", () => { if (SeekStoryBoundary(false)) return;", view, StringComparison.Ordinal);
        Assert.Contains("\"Go to Out\", () => { if (!SeekStoryBoundary(true)) Seek(", view, StringComparison.Ordinal);
        Assert.Contains("var (source, edited) = story.Boundary(end);", view, StringComparison.Ordinal);
    }

    [Fact]
    public void AnEditedSeekInAStoryGoesBySourceUntilTheStoryRunsOnThePreviewsClock()
    {
        // The preview's clock: the story's first piece is a Rewrite take 1 s longer than the words it replaced.
        var (model, plan, legacy) = TouchingReverseStory();
        var offset = (long)plan.SampleRate;
        var pieces = new TimelinePieces(legacy).Pieces.Select((piece, index) => new VoiceLabOutputPiece(
            index == 0 ? VoiceLabOutputPieceKind.Synth : VoiceLabOutputPieceKind.Source,
            (long)Math.Round(piece.Source.Start * plan.SampleRate), (long)Math.Round(piece.Source.End * plan.SampleRate),
            (long)Math.Round(piece.Edited.Start * plan.SampleRate) + (index == 0 ? 0 : offset),
            (long)Math.Round(piece.Edited.End * plan.SampleRate) + offset, null, null, null)).ToArray();
        var preview = new RenderTimeline.VoiceLab(new(plan.SampleRate, plan.TotalSamples, pieces, [], VoiceLabOutputScope.Clip("clip-1"))
            { PartSeams = plan.PartSeams.Select(seam => seam + offset).ToArray() });
        Assert.Equal(legacy.Duration + 1, preview.Duration, 6);

        // After a project change the story runs on the edit plan until the preview hands it its timeline. A scrub at 7 s seeks the
        // preview where that source plays on its clock (8 s), not at 7 s; End seeks the preview's end, not 1 s short.
        var reloading = new TimelineStory(model, plan);
        Assert.Null(reloading.PreviewClock);
        var scrub = reloading.Seek(7, true);
        Assert.Null(scrub.Edited);
        Assert.Equal(8, PageSeek(preview, (scrub.Source, scrub.Edited)), 6);
        Assert.Equal(preview.Duration, PageSeek(preview, reloading.Boundary(true)), 9);
        Assert.Equal(0, PageSeek(preview, reloading.Boundary(false)), 9);

        // On the preview's clock the edited time goes through as it is.
        var ready = new TimelineStory(model, plan, preview);
        Assert.Same(preview, ready.PreviewClock);
        Assert.Equal(8, Assert.NotNull(ready.Seek(8, true).Edited), 9);
        Assert.Equal(8, ready.PreviewSeekTime(ready.Seek(8, true)), 9);
        Assert.Equal(preview.Duration, PageSeek(preview, ready.Boundary(true)), 9);

        var seam = reloading.Bands(false)[1].Range.Start;
        var shown = reloading.Seek(seam, false);
        Assert.Equal(seam, reloading.Playhead(shown.Source, false, shown.Edited, shown.ShowCutsPosition), 9);
        Assert.Null(shown.Edited);
        Assert.Equal(ready.Bands(true)[1].Range.Start, ready.PreviewSeekTime(shown), 9);

        // Esc after a scrub puts the playhead back by its edited time only while the story still runs on the clock it was taken on.
        var view = File.ReadAllText(Path.Combine(AppRoot, "Controls", "TimelineView.cs"));
        var items = File.ReadAllText(Path.Combine(AppRoot, "Controls", "TimelineView.Items.cs"));
        Assert.Contains("scrubOrigin = CaptureDragPosition();", view, StringComparison.Ordinal);
        Assert.Contains("overviewPosition = CaptureDragPosition();", view, StringComparison.Ordinal);
        Assert.Contains("model?.CaptureTimelineDrag(story)", items, StringComparison.Ordinal);
        Assert.Contains("target => Seek(target.Source, target.Edited, target.ShowCutsPosition)", items, StringComparison.Ordinal);
        Assert.Contains("story = model.IsStoryClip ? new(model, plan, storyRendering) : null;", view, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public async Task EscapeRestoresShowCutsPreviewAtSeamBeforeFullyCutLastPart(bool pending, bool clockChanged)
    {
        var (original, _, _) = TouchingNonAdjacentStory();
        var project = original.Project;
        var model = new EditorViewModel(project with { Edits = project.Edits with { CutWordIds = ["t25", "t26", "t27", "t28", "t29"] } });
        var plan = TimelineLayout.Plan(model);
        var timeline = new RenderTimeline.Legacy(plan);
        var story = new TimelineStory(model, plan, timeline);
        var end = story.Seek(story.Duration(false), false);
        if (pending) model.BeginTimelineSeek(end);
        else Assert.True(model.TrySetPreviewPosition(end.Source, timeline.Duration));
        var drawn = model.StoryPlayhead(story, false);
        Assert.NotEqual(end.Source, story.SourceAt(drawn, false));
        Assert.NotEqual(end.ShowCutsPosition, drawn);
        var origin = model.CaptureTimelineDrag(story);

        var active = clockChanged ? new TimelineStory(model, plan, new RenderTimeline.Legacy(plan)) : story;
        double? preview = null;
        await RunSeek(story.Seek(1, false));
        Assert.Equal(1, preview);

        TimelineSeek? restored = null;
        var restore = Task.CompletedTask;
        model.RestoreTimelineDrag(origin, active, seek => { restored = seek; restore = RunSeek(seek); });
        await restore;

        Assert.Equal(timeline.Duration, preview);
        Assert.NotNull(restored);
        Assert.Equal(end.Source, restored.Source);
        Assert.Equal(pending ? end.ShowCutsPosition : null, restored.ShowCutsPosition);
        Assert.Equal(pending ? end.Edited : clockChanged ? null : timeline.Duration, restored.Edited);
        Assert.Null(model.ShowCutsPlayhead);

        Task RunSeek(TimelineSeek seek)
        {
            model.BeginTimelineSeek(seek);
            return model.RunTimelineSeekAsync(seek, () => Task.CompletedTask, () =>
            {
                var target = seek.ShowCutsPosition is null ? PageSeek(timeline, (seek.Source, seek.Edited)) : model.ResolveShowCutsSeek(seek, active);
                if (target is not null) preview = target;
                return Task.FromResult(target);
            });
        }
    }

    [Fact]
    public async Task ShowCutsSeekPublishesTheInstalledClockBeforeTheNextPresenterTick()
    {
        var (model, plan, timeline) = TouchingNonAdjacentStory();
        var reloading = new TimelineStory(model, plan);
        var seam = reloading.Bands(false)[2].Range.Start;
        var seek = reloading.Seek(seam, false);
        model.BeginTimelineSeek(seek);
        var install = new TaskCompletionSource<TimelineStory>(TaskCreationOptions.RunContinuationsAsynchronously);
        var dispatched = new TaskCompletionSource<double?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var complete = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run = model.RunTimelineSeekAsync(seek, () => Task.CompletedTask, async () =>
        {
            var active = await install.Task;
            var resolved = model.ResolveShowCutsSeek(seek, active);
            dispatched.SetResult(resolved);
            await complete.Task;
            return resolved;
        });
        Assert.Equal(seam, model.StoryPlayhead(reloading, false), 9);
        Assert.True(model.SetTimelineRangeEdge(true, reloading, false));
        Assert.True(model.ClearExactRange());

        var installed = new TimelineStory(model, plan, timeline);
        install.SetResult(installed);
        Assert.Same(dispatched.Task, await Task.WhenAny(dispatched.Task, run));
        var target = Assert.NotNull(await dispatched.Task);
        Assert.Equal(installed.Bands(true)[2].Range.Start, target, 9);
        Assert.Equal(1, installed.PartAt(installed.Playhead(seek.Source, false, null), false));
        Assert.False(model.TrySetPreviewPosition(installed.SourceAt(0, true), 0));
        Assert.Equal(seam, model.StoryPlayhead(installed, false), 9);
        Assert.True(model.SetTimelineRangeEdge(true, installed, false));
        Assert.True(model.ClearExactRange());

        complete.SetResult();
        await run;
        Assert.Null(model.ShowCutsPlayhead);
        Assert.Equal(seam, model.StoryPlayhead(installed, false), 9);
        Assert.True(model.SetTimelineRangeEdge(true, installed, false));
        var range = Assert.NotNull(model.ExactRangeSource);
        Assert.Equal(seek.Source, range.Start, 9);
        Assert.Equal(installed.SourceAt(installed.Duration(false), false), range.End, 9);
        Assert.True(model.ClearExactRange());
        Assert.False(model.SetTimelineRangeEdge(false, installed, false));
    }

    [Fact]
    public async Task ShowCutsClickAfterInstallSupersedesThePendingSeekWithoutAcceptingCarryOverTicks()
    {
        var (model, plan, timeline) = TouchingNonAdjacentStory();
        var reloading = new TimelineStory(model, plan);
        var installed = new TimelineStory(model, plan, timeline);
        var first = reloading.Seek(1, false);
        model.BeginTimelineSeek(first);
        var earlier = new TaskCompletionSource<double?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var firstRun = model.RunTimelineSeekAsync(first, () => Task.CompletedTask, () => earlier.Task);

        var seam = installed.Bands(false)[2].Range.Start;
        var latest = installed.Seek(seam, false);
        model.BeginTimelineSeek(latest);
        var later = new TaskCompletionSource<double?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var latestRun = model.RunTimelineSeekAsync(latest, () => Task.CompletedTask, () => later.Task);
        var target = Assert.NotNull(model.ResolveShowCutsSeek(latest, installed));
        Assert.Null(model.ResolveShowCutsSeek(first, installed));
        Assert.False(model.TrySetPreviewPosition(first.Source, 1));
        earlier.SetResult(1);
        await firstRun;
        Assert.False(model.TrySetPreviewPosition(first.Source, 1));
        Assert.Equal(seam, model.StoryPlayhead(installed, false), 9);
        Assert.Equal(target, model.StoryPlayhead(installed, true), 9);
        Assert.True(model.SetTimelineRangeEdge(true, installed, false));

        later.SetResult(target);
        await latestRun;
        Assert.True(model.TrySetPreviewPosition(latest.Source, target));
    }

    [Fact]
    public async Task PlaySupersedesShowCutsSeekStillPreparing()
    {
        var (model, plan, timeline) = TouchingNonAdjacentStory();
        var story = new TimelineStory(model, plan, timeline);
        var seek = story.Seek(story.Bands(false)[2].Range.Start, false);
        model.BeginTimelineSeek(seek);
        var preparation = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var dispatched = false;
        var seekRun = model.RunTimelineSeekAsync(seek, () => preparation.Task, () =>
        {
            dispatched = true;
            return Task.FromResult<double?>(null);
        });

        var refresh = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var playback = new PlaybackToggle();
        playback.Refreshing(refresh.Task);
        var play = playback.PausesAsync(model, () => false);
        preparation.SetResult();
        await seekRun;
        Assert.False(play.IsCompleted);
        refresh.SetResult();
        Assert.False(await play);
        Assert.False(dispatched);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UnsuccessfulShowCutsSeekReleasesThePresenterClock(bool canceled)
    {
        var (model, plan, timeline) = TouchingNonAdjacentStory();
        var story = new TimelineStory(model, plan, timeline);
        var seek = story.Seek(story.Bands(false)[2].Range.Start, false);
        model.BeginTimelineSeek(seek);
        var pending = new TaskCompletionSource<double?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var run = model.RunTimelineSeekAsync(seek, () => Task.CompletedTask, () => pending.Task);
        var carryOver = story.SourceAt(0, true);
        Assert.False(model.TrySetPreviewPosition(carryOver, 0));
        if (canceled)
        {
            pending.SetCanceled(TestContext.Current.CancellationToken);
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => run);
        }
        else
        {
            pending.SetException(new InvalidOperationException());
            await Assert.ThrowsAsync<InvalidOperationException>(() => run);
        }
        Assert.True(model.TrySetPreviewPosition(carryOver, 0));
    }

    // MARK: The exact range

    [Fact]
    public void SnapOffKeepsAFrameRoundedRangeAndSelectsTheWordsWhollyInside()
    {
        var model = Model();
        Assert.True(model.SetExactRange(17.06, 12.84, 17.06));
        var range = Assert.IsType<TimelineExactRange>(model.ExactRange);
        // 12.84 s and 17.06 s fall on frames 385.2 and 511.8 of 30 fps: the nearest frames are 385 and 512.
        Assert.Null(range.Recording);
        Assert.Equal(385, range.Start * 30, 6);
        Assert.Equal(512, range.End * 30, 6);
        Assert.Equal((model.Index("t13"), model.Index("t16")), (model.SelectionStart, model.SelectionEnd));
        Assert.Equal("4.23" + (char)0xA0 + "s · 0:12.83–0:17.07", model.ExactRangeReadout);
        Assert.Equal((385.0 / 30, 512.0 / 30), model.AskClaude.TimeRange);
        Assert.Equal("Exact range, 4 words inside", model.TimelineSelectionStatus);
        Assert.False(model.TimelineCanCut);
        Assert.False(model.CanUndo);
        Assert.False(model.IsDirty);
    }

    [Fact]
    public void RangesWordsAndItemsReplaceEachOtherAndEscapeClearsTheRange()
    {
        var model = Model();
        var changes = 0;
        model.SelectionChanged += (_, _) => changes++;
        model.SetExactRange(11.5, 13.9, 11.5);
        Assert.Equal((model.Index("t12"), model.Index("t13")), (model.SelectionStart, model.SelectionEnd));
        Assert.True(changes > 0);
        // An item selection clears the words through ClearSelection; it clears the range too.
        model.ClearSelection();
        Assert.Null(model.ExactRange);
        Assert.False(model.HasSelection);
        Assert.Null(model.AskClaude.TimeRange);
        model.SetExactRange(11.5, 13.9, 11.5);
        model.Select(model.Index("t20"));
        Assert.Null(model.ExactRange);
        Assert.Equal(model.Index("t20"), model.SelectionStart);
        model.SetExactRange(11.5, 13.9, 11.5);
        Assert.True(model.ClearExactRange());
        Assert.Null(model.ExactRange);
        Assert.False(model.HasSelection);
        Assert.Null(model.AskClaude.TimeRange);
        Assert.False(model.ClearExactRange());
        // A range of no words, as a drag inside a gap leaves, is still a range an item selection replaces.
        model.SetExactRange(12.85, 12.95, 12.85);
        Assert.NotNull(model.ExactRange);
        Assert.False(model.HasSelection);
        Assert.Equal("Exact range", model.TimelineSelectionStatus);
        model.ClearSelection();
        Assert.Null(model.ExactRange);
        Assert.False(model.CanUndo);
    }

    [Fact]
    public void ShiftClickExtendsByFrameWithSnapOffAndByWordWithItOn()
    {
        var model = Model();
        model.SetExactRange(12.4, 13.5, 12.4);
        Assert.True(model.ExtendTimelineSelection(16.42, exact: true, time => time, false, 48000, null));
        var range = Assert.IsType<TimelineExactRange>(model.ExactRange);
        Assert.Equal(12.4, range.Start, 6);
        Assert.Equal(493, range.End * 30, 6);
        Assert.Equal((model.Index("t13"), model.Index("t15")), (model.SelectionStart, model.SelectionEnd));
        Assert.True(model.ExtendTimelineSelection(18.7, exact: false, time => time, false, 48000, null));
        Assert.Null(model.ExactRange);
        // Word grain: In snaps to word 12's start, Out to word 18's end.
        Assert.Equal((model.Index("t12"), model.Index("t18")), (model.SelectionStart, model.SelectionEnd));
        Assert.Equal("7 words", model.TimelineSelectionStatus);
        Assert.False(model.CanUndo);
    }

    [Fact]
    public void AShiftPressExtendsOnReleaseAndCtrlNStaysWithTheTimelineDuringACtrlDrag()
    {
        // TimelineView needs WinUI, so its pointer wiring is checked in the source (CI's Windows run drives it).
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        var source = File.ReadAllText(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Controls/TimelineView.cs"));
        string Body(string name)
        {
            var start = source.IndexOf($"private void {name}(", StringComparison.Ordinal);
            Assert.True(start >= 0, name);
            var end = source.IndexOf("\n    private ", start + 1, StringComparison.Ordinal);
            return source[start..end];
        }
        // The press only marks a pending extend; the release extends unless the pointer moved 3 epx, which keeps the Shift+drag scrub.
        Assert.DoesNotContain("ExtendTimelineSelection", Body("ScrubPressed"));
        Assert.Contains("extendPending = shift && !control && !ruler", Body("ScrubPressed"));
        Assert.Matches(@"if \(extendPending\)\s*\{\s*if \(Math\.Abs\(args\.GetCurrentPoint\(track\)\.Position\.X - selectOrigin\.X\) < 3\) return;", Body("Scrub"));
        Assert.Matches(@"if \(extendPending && model is not null\) \{ extendPending = false; model\.ExtendTimelineSelection", Body("ScrubReleased"));
        // Ctrl+N would open a window in the middle of a Ctrl+drag.
        Assert.Matches(@"slider\.ProcessKeyboardAccelerators \+= \(_, args\) => \{ if \(\(selecting \|\| ranging\) && args\.Key == VirtualKey\.N\) args\.Handled = true; \};", source);
        var design = File.ReadAllText(Path.Combine(root, "doc/design.md"));
        Assert.DoesNotContain("Ctrl+drag with Snap off, or Alt or N held", design);
    }

    [Fact]
    public void SeveralRecordingsKeepTheRangeInTheRecordingItBeganIn()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"));
        var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [], ActiveClipId = null } });
        var clock = Assert.IsType<ProjectClock>(model.RecordingClock);
        var second = clock.Regions[^1];
        var offset = (double)second.OffsetSamples / clock.SampleRate;
        Assert.True(model.SetExactRange(offset + 0.2, offset - 2, offset + 0.2));
        var range = Assert.IsType<TimelineExactRange>(model.ExactRange);
        Assert.Equal(second.Key, range.Recording);
        Assert.Equal(0, range.Start);
        Assert.Equal(0.2, range.End, 6);
        var source = Assert.IsType<TimeRange>(model.ExactRangeSource);
        Assert.Equal(offset, source.Start, 6);
        Assert.Equal(offset + 0.2, source.End, 6);
    }

    [Fact]
    public void BandAndWashDrawTheRangeNotTheWords()
    {
        var model = Model();
        model.SetExactRange(12.84, 17.06, 12.84);
        var scene = new TimelineScene();
        scene.Build(model, TimelineLayout.Plan(model), new(10, 20), [], 1000, false);
        var band = Assert.Single(scene.Layers[8]);
        Assert.Equal((385.0 / 30 - 10) * 100, band.X, 6);
        Assert.Equal(127.0 / 30 * 100, band.Width, 6);
        model.ClearExactRange();
        model.Select(model.Index("t13")); model.Select(model.Index("t16"), true);
        scene.Build(model, TimelineLayout.Plan(model), new(10, 20), [], 1000, false);
        Assert.Equal(300, Assert.Single(scene.Layers[8]).X, 6);
    }

    // MARK: I and O

    [Fact]
    public void IAndOOnTheTimelineSetTheRangeAtThePlayheadAndTheTranscriptKeepsClipEdges()
    {
        var model = Model();
        Assert.Equal(TimelineShortcut.RangeIn, TimelineKeys.Resolve('I', false, false, false));
        Assert.Equal(TimelineShortcut.RangeOut, TimelineKeys.Resolve('O', false, false, false));
        var clip = model.ActiveClip;
        model.SourceTime = 12.34;
        Assert.True(model.SetExactRangeEdge(true));
        var range = Assert.IsType<TimelineExactRange>(model.ExactRange);
        var scopeEnd = EditingAlgorithms.ClipTimes(model.Words, model.Index("t10"), model.Index("t29")).End;
        Assert.Equal(370, range.Start * 30, 6);
        Assert.Equal(Math.Round(scopeEnd * 30, MidpointRounding.AwayFromZero), range.End * 30, 6);
        model.SourceTime = 15.5;
        Assert.True(model.SetExactRangeEdge(false));
        range = Assert.IsType<TimelineExactRange>(model.ExactRange);
        Assert.Equal(15.5, range.End, 6);
        Assert.Equal(370, range.Start * 30, 6);
        Assert.Equal(clip, model.ActiveClip);
        Assert.False(model.CanUndo);
        // In the transcript I still sets the clip's start at the caret.
        model.Select(model.Index("t12"));
        Assert.Null(model.ExactRange);
        model.SetClipEdgeAtCaret(true);
        Assert.Equal("t12", model.ActiveClip?.StartWordId);
    }

    // MARK: Range actions

    [Fact]
    public void RangeActionsPlayTheRangeAndAddATitleTrimAnItemOrMakeAClipAsOrdinaryUndoSteps()
    {
        var model = Model();
        const string hint = EditorViewModel.TimelineRangeHint;
        Assert.Equal(hint, model.TimelinePlayRangeReason);
        Assert.Equal(hint, model.TimelineAddTitleReason);
        Assert.Equal(hint, model.TimelineTrimToRangeReason);
        Assert.Equal(hint, model.TimelineMakeClipReason);
        Assert.Equal(hint, model.TimelineSelectionStatus);
        model.SetExactRange(12.4, 17.06, 12.4);
        var outPoint = 512.0 / 30;
        // Play range asks the page to play from In and stop at Out.
        TimeRange? played = null;
        model.TimelineRangePlayRequested += (_, range) => played = range;
        Assert.True(model.PlayTimelineRange());
        Assert.Equal(12.4, played!.Value.Start, 6);
        Assert.Equal(outPoint, played.Value.End, 6);
        // Cut range is shown but cuts nothing yet.
        Assert.False(model.TimelineCanCut);
        string? announced = null;
        model.Announcement += (_, text) => announced = text;
        model.CutSelection();
        Assert.Equal(EditorViewModel.TimelineCutRangeReason, announced);
        Assert.Equal(["t14", "t15"], model.State!.CutWordIds.Order());
        Assert.False(model.CanUndo);
        Assert.NotNull(model.TimelineAskClaudeReason);
        // Add title over the range, one "Add title" step.
        var firstId = Assert.IsType<string>(model.AddTimelineTitleOverRange());
        var title = Effect(model, firstId);
        Assert.Equal(("title", "Title", "clip-1"), (title.Kind, title.Text, title.ClipId));
        Assert.Equal(12.4, title.Start, 6);
        Assert.Equal(outPoint, title.End, 6);
        Assert.Equal("Add title", model.UndoActionName);
        // Trim item to range: a second title over 18.5–20.5, trimmed to 19–20 s in one "Trim to range" step.
        model.SetExactRange(18.5, 20.5, 18.5);
        var secondId = Assert.IsType<string>(model.AddTimelineTitleOverRange());
        model.SetExactRange(19, 20, 19);
        Assert.Equal(new TimelineItemId(TimelineItemType.Effect, secondId), model.TimelineRangeTrimTarget?.Id);
        Assert.Null(model.TimelineTrimToRangeReason);
        Assert.True(model.TrimTimelineItemToRange());
        var trimmed = Effect(model, secondId);
        Assert.Equal(19, trimmed.Start, 3);
        Assert.Equal(20, trimmed.End, 3);
        Assert.Equal("Trim to range", model.UndoActionName);
        Assert.Equal("The title already fits inside the range.", model.TimelineTrimToRangeReason);
        model.Undo();
        Assert.Equal((18.5, 20.5), (Effect(model, secondId).Start, Effect(model, secondId).End));
        Assert.Equal("Add title", model.UndoActionName);
        // Make clip: In snaps to word 12's start and Out to word 16's end.
        model.SetExactRange(12.4, 17.06, 12.4);
        Assert.Null(model.TimelineMakeClipReason);
        Assert.NotNull(model.MakeClip());
        Assert.Equal(("t12", "t16"), (model.ActiveClip?.StartWordId, model.ActiveClip?.EndWordId));
        Assert.Equal("Make clip", model.UndoActionName);
        Assert.Null(model.ExactRange);
    }

    [Fact]
    public void ARangeInAGapMakesAClipOnlyFromAWordItReachesAndCannotTrimWithoutAnItem()
    {
        var model = Model();
        model.SetExactRange(12.84, 13.02, 12.84);
        Assert.False(model.HasSelection);
        // The range reaches into word 13. In snaps to word 13's start and Out to word 12's end; crossed, the clip is the word
        // nearest the middle.
        Assert.Equal((model.Index("t13"), model.Index("t13")), model.TimelineRangeClipWords);
        Assert.Null(model.TimelineMakeClipReason);
        Assert.Equal("Put the range over a title, picture, sound or song to trim it.", model.TimelineTrimToRangeReason);
        Assert.Null(model.TimelinePlayRangeReason);
        Assert.Null(model.TimelineAddTitleReason);
        // A range wholly inside the pause covers no word, so Make clip says why instead of reaching for a neighbour.
        model.SetExactRange(12.82, 12.98, 12.82);
        Assert.Null(model.TimelineRangeClipWords);
        Assert.Equal("There are no words in this range to make a clip from.", model.TimelineMakeClipReason);
        var clips = model.Project.Edits.Clips.Count;
        Assert.Null(model.MakeClip());
        Assert.Equal(clips, model.Project.Edits.Clips.Count);
        Assert.Null(model.TimelinePlayRangeReason);
    }

    [Fact]
    public void MakeClipFromARangeSnapsOnlyToWordsTheRangeOverlaps()
    {
        // Word 13 is short (12.85–12.95), just after word 12's tail. A range over that tail makes a clip of word 12, never of the
        // short word beside it that the range doesn't reach.
        var model = Model(("t13", 12.85, 12.95));
        model.SetExactRange(12.6, 12.8, 12.6);
        Assert.False(model.HasSelection);
        Assert.Equal((model.Index("t12"), model.Index("t12")), model.TimelineRangeClipWords);
        Assert.Null(model.TimelineMakeClipReason);
        Assert.NotNull(model.MakeClip());
        Assert.Equal(("t12", "t12"), (model.ActiveClip?.StartWordId, model.ActiveClip?.EndWordId));
    }

    [Fact]
    public void EveryMakeClipEntryPointGatesOnTheTimelineReason()
    {
        // A range that reaches a word without holding it whole selects no word, yet makes a clip: the ClipBar, the command palette
        // and the edit bar all ask TimelineMakeClipReason, never HasSelection.
        var pages = string.Concat(Directory.EnumerateFiles(Path.Combine(AppRoot, "Pages"), "EditorPage*.cs").Select(File.ReadAllText));
        Assert.DoesNotMatch(@"MakeClipCommand\.IsEnabled\s*=[^;]*HasSelection", pages);
        Assert.Equal(2, Regex.Matches(pages, @"MakeClipCommand\.IsEnabled\s*=[^;]*ViewModel\.TimelineMakeClipReason is null").Count);
        Assert.Matches(@"Command\(""clip\.make"",[^\n]*ViewModel\.TimelineMakeClipReason is null", pages);
        Assert.DoesNotMatch(@"Command\(""clip\.make"",[^\n]*HasSelection", pages);
        Assert.Contains("model => model.TimelineMakeClipReason is null", EditBarSource, StringComparison.Ordinal);
    }

    [Fact]
    public void PlayRangeStopsAtOutOnTheEditedClockOfTheTimelineItSeeksOn()
    {
        // A story that plays words 20–24, then words 10–12: after part 1 the source clock runs back before Out, so a stop on the
        // source clock never comes.
        var model = Model();
        var story = model.Project.Edits.Clips[0] with { StartWordId = "t10", EndWordId = "t24", Parts = [new("p1", "t20", "t24"), new("p2", "t10", "t12")] };
        model = new(model.Project with { Edits = model.Project.Edits with { Clips = [story], CutWordIds = [] } });
        Assert.True(model.IsStoryClip);
        model.SetExactRange(23, 40, 23);
        var range = Assert.IsType<TimeRange>(model.TimelineActionRange);
        var timeline = new RenderTimeline.Legacy(TimelineLayout.Plan(model));
        var play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, range));
        Assert.Equal(timeline.MapTime(range.Start), play.Start, 9);
        Assert.Equal(timeline.MapEndTime(range.End), play.Stop, 9);
        Assert.True(play.Stop > play.Start);
        Assert.True(play.Stop <= timeline.MapTime(model.Words[model.Index("t10")].Start) + 1e-9);
        // The page seeks and stops on that one render timeline, on the edited clock.
        var page = File.ReadAllText(Path.Combine(AppRoot, "Pages", "EditorPage.xaml.cs"));
        var start = page.IndexOf("private async Task PlayTimelineRangeAsync(", StringComparison.Ordinal);
        var body = page[start..page.IndexOf("    private ", start + 1, StringComparison.Ordinal)];
        Assert.Contains("EditorViewModel.TimelineRangePlayback(snapshot.Timeline, range)", body, StringComparison.Ordinal);
        Assert.Contains("previewStop = (play.Stop, true);", body, StringComparison.Ordinal);
        Assert.DoesNotContain("range.End", body, StringComparison.Ordinal);
    }

    [Fact]
    public void PlayRangeStartsAtTheFirstSoundInsideTheRangeWhenInIsCutAtTheHeadOfAPartThatPlaysFirst()
    {
        // A story that plays words 20–24, then words 10–12, with word 20 cut. In lies in that cut, where no piece plays; the source
        // clock there runs on from words 10–12, which play last, so In mapped as it stands would start after Out.
        var model = Model();
        var story = model.Project.Edits.Clips[0] with { StartWordId = "t10", EndWordId = "t24", Parts = [new("p1", "t20", "t24"), new("p2", "t10", "t12")] };
        model = new(model.Project with { Edits = model.Project.Edits with { Clips = [story], CutWordIds = ["t20"] } });
        Assert.True(model.SetExactRange(20.1, 23, 20.1));
        var range = Assert.IsType<TimeRange>(model.TimelineActionRange);
        Assert.Null(model.TimelinePlayRangeReason);
        var timeline = new RenderTimeline.Legacy(TimelineLayout.Plan(model));
        var play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, range));
        // From the first sound of word 21 (part 1 plays first, from 0) to Out, all before part 2's words.
        var firstKept = timeline.MapTime(model.Words[model.Index("t21")].Start);
        Assert.InRange(play.Start, 0, firstKept);
        Assert.Equal(timeline.MapEndTime(range.End), play.Stop, 9);
        Assert.True(play.Stop > play.Start);
        Assert.True(play.Stop <= timeline.MapTime(model.Words[model.Index("t10")].Start) + 1e-9);

        // Part 2 plays last, from earlier source: In cut at its head (word 10) starts at word 11, never at the story's start.
        model = new(model.Project with { Edits = model.Project.Edits with { CutWordIds = ["t10"] } });
        Assert.True(model.SetExactRange(10.1, 12.5, 10.1));
        range = Assert.IsType<TimeRange>(model.TimelineActionRange);
        timeline = new RenderTimeline.Legacy(TimelineLayout.Plan(model));
        play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, range));
        Assert.InRange(play.Start, timeline.MapEndTime(model.Words[model.Index("t24")].End) - 1e-9, timeline.MapTime(model.Words[model.Index("t11")].Start));
        Assert.Equal(timeline.MapEndTime(range.End), play.Stop, 9);
    }

    [Fact]
    public void PlayRangeInAnOrdinaryClipMapsInAndOutAsTheyStand()
    {
        // Clip 1 (words 10–29, 14 and 15 cut): In inside the cut and Out in kept audio map straight onto the edited clock.
        var model = Model();
        Assert.True(model.SetExactRange(14.1, 16.5, 14.1));
        var range = Assert.IsType<TimeRange>(model.TimelineActionRange);
        var timeline = new RenderTimeline.Legacy(TimelineLayout.Plan(model));
        var play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, range));
        Assert.Equal(timeline.MapTime(range.Start), play.Start, 9);
        Assert.Equal(timeline.MapEndTime(range.End), play.Stop, 9);
        // Wholly inside the cut: nothing plays.
        Assert.True(model.SetExactRange(14.1, 14.7, 14.1));
        Assert.Null(EditorViewModel.TimelineRangePlayback(timeline, Assert.IsType<TimeRange>(model.TimelineActionRange)));
    }

    [Fact]
    public void PlayRangeAcrossStoryPartsThatPlayOutOfSourceOrderPlaysFromWhereItFirstPlays()
    {
        // Words 30–32 play first, then words 10–12; a word selection can span both parts.
        var model = Model();
        var story = model.Project.Edits.Clips[0] with { StartWordId = "t10", EndWordId = "t32", Parts = [new("p1", "t30", "t32"), new("p2", "t10", "t12")] };
        model = new(model.Project with { Edits = model.Project.Edits with { Clips = [story], CutWordIds = [] } });
        Assert.True(model.IsStoryClip);
        // The whole story selected plays all of it, not only part 2 (the earlier source, which plays last).
        model.Select(model.Index("t10")); model.Select(model.Index("t32"), true);
        var timeline = new RenderTimeline.Legacy(TimelineLayout.Plan(model));
        var play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, Assert.IsType<TimeRange>(model.TimelineActionRange)));
        Assert.Equal(0, play.Start, 9);
        Assert.Equal(timeline.Duration, play.Stop, 9);

        // Words 11–31 in a story that also plays words 40–42 last, with word 12 cut: every word of it plays, from words 30 and 31,
        // which play first, through word 11 at the end of part 2 (words 32 and 10 play between them), rather than word 11 alone.
        story = story with { EndWordId = "t42", Parts = [.. story.Parts!, new("p3", "t40", "t42")] };
        model = new(model.Project with { Edits = model.Project.Edits with { Clips = [story], CutWordIds = ["t12"] } });
        model.Select(model.Index("t11")); model.Select(model.Index("t31"), true);
        Assert.Null(model.TimelinePlayRangeReason);
        timeline = new RenderTimeline.Legacy(TimelineLayout.Plan(model));
        play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, Assert.IsType<TimeRange>(model.TimelineActionRange)));
        var partTwo = new TimelinePieces(timeline).Pieces.Where(piece => piece.Source.Start < 13 && piece.Source.End > 9).ToArray();
        Assert.Equal(0, play.Start, 9);
        Assert.Equal(partTwo.Max(piece => piece.Edited.End), play.Stop, 9);
        Assert.True(play.Stop > timeline.MapEndTime(model.Words[model.Index("t11")].End) - 1e-9);
        Assert.True(play.Stop < timeline.Duration - 1);
    }

    /// <summary>A story whose parts touch in the take, with every word <paramref name="shift"/> seconds later: words 25–29 (Edited 0–5)
    /// play before words 20–24 (Edited 5–10), and the parts meet off the frame grid (24.91 s or 24.925 s) unless the shift is 0. In at
    /// the first part's start or Out at the second part's end never rounds into the other part, so the band and Play range stay in the
    /// part the range was made in. At 48 kHz the parts meet on a sample, so the earlier part's last piece ends on the later part's
    /// first sample.</summary>
    [Theory]
    [InlineData(0, 44100)]
    [InlineData(0.01, 44100)]
    [InlineData(0.025, 44100)]
    [InlineData(0, 48000)]
    [InlineData(0.01, 48000)]
    [InlineData(0.025, 48000)]
    public void ARangeAtAStoryPartEdgeOffTheFrameGridStaysInThatPart(double shift, int rate)
    {
        var cases = new (string Name, int Part, double From, double To, Action<EditorViewModel, TimelineStory, EditPlan> Mark)[]
        {
            ("O in the first part", 0, 0, 3, (model, story, _) => { model.SourceTime = story.SourceAt(3, true); Assert.True(model.SetExactRangeEdge(false)); }),
            ("A drag from the first part's start", 0, 0, 3, (model, story, plan) =>
                Assert.True(model.SetExactRangeByDrag(0, 3, story.Duration(true), time => story.SourceAt(time, true), true, plan.SampleRate, story))),
            ("I in the second part", 1, 8, 10, (model, story, _) => { model.SourceTime = story.SourceAt(8, true); Assert.True(model.SetExactRangeEdge(true)); }),
            ("A drag to the second part's end", 1, 8, 10, (model, story, plan) =>
                Assert.True(model.SetExactRangeByDrag(8, 10, story.Duration(true), time => story.SourceAt(time, true), true, plan.SampleRate, story))),
        };
        foreach (var (caseName, index, from, to, mark) in cases)
        {
            var (model, plan, timeline, story, parts) = Story(shift, rate, "BA");
            Assert.Equal(parts[1].End, parts[0].Start, 6);
            Assert.Equal(10, timeline.Duration, 6);
            Assert.Equal([("B", 0.0, 5.0), ("A", 5.0, 10.0)], story.Bands(true).Select(band => (band.Part.Id, Math.Round(band.Range.Start, 3), Math.Round(band.Range.End, 3))));
            var name = $"{caseName} ({shift}, {rate} Hz)";
            mark(model, story, plan);
            var range = Assert.IsType<TimeRange>(model.ExactRangeSource);
            var part = parts[index];
            Assert.True(range.Start >= part.Start - 1e-6 && range.End <= part.End + 1e-6, $"{name}: {range} in {part}");
            var scene = new TimelineScene();
            scene.Build(model, plan, new(0, 10), [], 1000, true, story);
            var band = Assert.Single(scene.Layers[8]);
            Assert.True(Math.Abs(band.X / 100 - from) < Frame && Math.Abs((band.X + band.Width) / 100 - to) < Frame,
                $"{name}: band {band.X / 100}–{(band.X + band.Width) / 100}");
            Assert.Null(model.TimelinePlayRangeReason);
            var play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, range));
            Assert.True(Math.Abs(play.Start - from) < Frame && Math.Abs(play.Stop - to) < Frame, $"{name}: plays {play.Start}–{play.Stop}");
            // Reaching less than a sample into the part that touches it, the range still plays and draws only its own part.
            var touching = index == 0 ? new TimeRange(range.Start - 1e-7, range.End) : new TimeRange(range.Start, range.End + 1e-7);
            var reach = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, touching));
            Assert.True(Math.Abs(reach.Start - play.Start) < 1e-6 && Math.Abs(reach.Stop - play.Stop) < 1e-6, $"{name}: reach plays {reach.Start}–{reach.Stop}");
            var drawn = Assert.IsType<(double Start, double End)>(story.Span(touching, true));
            Assert.True(Math.Abs(drawn.Start - from) < Frame && Math.Abs(drawn.End - to) < Frame, $"{name}: reach draws {drawn.Start}–{drawn.End}");
        }
    }

    /// <summary>Three parts that touch in the take (A is words 20–24, B 25–29 and C 30–34, every word <paramref name="shift"/> s
    /// later), 5 s each in <paramref name="layout"/>'s play order. A range at either edge of any part, made with I, O or a drag on
    /// either axis, stays in that part, draws its band over just its share of the part and plays it.</summary>
    [Theory]
    [InlineData("CAB", 0.025, 48000)]
    [InlineData("BAC", 0.025, 48000)]
    [InlineData("ACB", 0.025, 48000)]
    [InlineData("CBA", 0.025, 48000)]
    [InlineData("BA", 0, 48000)]
    [InlineData("CAB", 0.01, 44100)]
    [InlineData("CBA", 0.025, 44100)]
    public void ARangeAtAStoryPartEdgeDrawsInEveryLayout(string layout, double shift, int rate)
    {
        for (var slot = 0; slot < layout.Length; slot++)
        {
            var at = slot * 5.0;
            var cases = new (string Name, bool Edited, double From, double To, Func<EditorViewModel, TimelineStory, double, bool> Mark)[]
            {
                ("I", true, at + 2, at + 5, (model, story, _) => { model.SourceTime = story.SourceAt(at + 2, true); return model.SetExactRangeEdge(true); }),
                ("O", true, at, at + 3, (model, story, _) => { model.SourceTime = story.SourceAt(at + 3, true); return model.SetExactRangeEdge(false); }),
                ("a drag to the part's end", true, at + 2, at + 5, (model, story, rate) => Drag(model, story, at + 2, at + 5, true, rate)),
                ("a drag from the part's end", true, at + 2, at + 5, (model, story, rate) => Drag(model, story, at + 5, at + 2, true, rate)),
                ("a drag from the part's start", true, at, at + 3, (model, story, rate) => Drag(model, story, at, at + 3, true, rate)),
                ("a Show cuts drag to the part's end", false, at + 2, at + 5, (model, story, rate) => Drag(model, story, at + 2, at + 5, false, rate)),
                ("a Show cuts drag from the part's end", false, at + 2, at + 5, (model, story, rate) => Drag(model, story, at + 5, at + 2, false, rate)),
                ("a Show cuts drag from the part's start", false, at, at + 3, (model, story, rate) => Drag(model, story, at, at + 3, false, rate)),
            };
            foreach (var (caseName, edited, from, to, mark) in cases)
            {
                var (model, plan, timeline, story, parts) = Story(shift, rate, layout);
                var name = $"{layout} part {slot + 1}, {caseName} ({shift}, {rate} Hz)";
                Assert.Equal(layout.Select((id, index) => (id.ToString(), index * 5.0, index * 5.0 + 5)),
                    story.Bands(true).Select(band => (band.Part.Id, Math.Round(band.Range.Start, 3), Math.Round(band.Range.End, 3))));
                Assert.True(mark(model, story, plan.SampleRate), name);
                var range = Assert.IsType<TimeRange>(model.ExactRangeSource);
                Assert.True(range.Start >= parts[slot].Start - 1e-6 && range.End <= parts[slot].End + 1e-6, $"{name}: {range} in {parts[slot]}");
                var scene = new TimelineScene();
                scene.Build(model, plan, new(0, story.Duration(edited)), [], story.Duration(edited) * 100, edited, story);
                var band = Assert.Single(scene.Layers[8]);
                Assert.True(Math.Abs(band.X / 100 - from) < Frame && Math.Abs((band.X + band.Width) / 100 - to) < Frame,
                    $"{name}: band {band.X / 100}–{(band.X + band.Width) / 100}");
                var play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, range));
                Assert.True(Math.Abs(play.Start - from) < Frame && Math.Abs(play.Stop - to) < Frame, $"{name}: plays {play.Start}–{play.Stop}");
            }
        }

        static bool Drag(EditorViewModel model, TimelineStory story, double anchor, double head, bool edited, double rate) =>
            model.SetExactRangeByDrag(anchor, head, story.Duration(edited), time => story.SourceAt(time, edited), edited, rate, story);
    }

    /// <summary>With the playhead on a part's first sample, which ends the part that touches it in the take (Home, or a seam where
    /// that part plays next), I marks from there to the end of the part the playhead shows; End then O marks the whole last part.
    /// The timeline names the part from where the playhead draws (<see cref="TimelineStory.PartAt"/>).</summary>
    [Theory]
    [InlineData("BA", 0.01, true)]
    [InlineData("BA", 0.01, false)]
    [InlineData("CAB", 0, true)]
    [InlineData("CAB", 0, false)]
    [InlineData("CAB", 0.025, true)]
    public void IOnAStoryPartsFirstSampleMarksThatPart(string layout, double shift, bool edited)
    {
        (string Name, double Edited, bool Start, int Part)[] cases =
        [
            ("Home then I", 0, true, 0), ("End then O", double.PositiveInfinity, false, layout.Length - 1),
            .. Enumerable.Range(1, layout.Length - 1).Select(slot => ($"I at the seam into part {slot + 1}", slot * 5.0, true, slot)),
        ];
        foreach (var (caseName, at, start, slot) in cases)
        {
            var (model, _, _, story, parts) = Story(shift, 48000, layout);
            var name = $"{layout} {caseName} ({shift}, {(edited ? "Edited" : "Show cuts")})";
            (double Source, double Edited) seek = double.IsInfinity(at) ? story.Boundary(true) : at == 0 ? story.Boundary(false) : (story.Seek(at, true).Source, at);
            model.SourceTime = seek.Source;
            Assert.True(model.SetExactRangeEdge(start, story.PartAt(story.Playhead(model.SourceTime, edited, seek.Edited), edited)), name);
            var range = Assert.IsType<TimeRange>(model.ExactRangeSource);
            var part = parts[slot];
            Assert.True(range.Start >= part.Start - 1e-6 && range.Start - part.Start < Frame && range.End <= part.End + 1e-6 && part.End - range.End < Frame,
                $"{name}: {range} for {part}");
        }
    }

    /// <summary>Words 25–29 (B, take 24.9–29.9) play before words 20–24 (A, 19.9–24.9). A drag across the seam keeps the anchor's side
    /// of it on the axis: from Edited 4 into A it marks B from the anchor to B's end, never B's start to the anchor, which is where the
    /// head lies in the take.</summary>
    [Fact]
    public void ADragAcrossABackwardSeamKeepsTheAnchorsSideOfThePart()
    {
        foreach (var edited in new[] { true, false })
        {
            var (model, plan, _, story, parts) = Story(0, 48000, "BA");
            Assert.True(model.SetExactRangeByDrag(4, 6, story.Duration(edited), time => story.SourceAt(time, edited), edited, plan.SampleRate, story));
            var range = Assert.IsType<TimeRange>(model.ExactRangeSource);
            Assert.Equal(28.9, range.Start, 6);
            Assert.Equal(parts[0].End, range.End, 6);
            Assert.True(model.SetExactRangeByDrag(6, 4, story.Duration(edited), time => story.SourceAt(time, edited), edited, plan.SampleRate, story));
            range = Assert.IsType<TimeRange>(model.ExactRangeSource);
            Assert.Equal(parts[1].Start, range.Start, 6);
            Assert.Equal(20.9, range.End, 6);
        }
    }

    /// <summary>At 30 fps the parts meet at 24.925 s, off the frame grid. A drag shorter than a frame at A's end (Edited 10) grows In
    /// backward inside A rather than Out into B, and at B's start (Edited 0) grows Out forward inside B.</summary>
    [Fact]
    public void ADragShorterThanAFrameAtAPartsEdgeGrowsInsideThePart()
    {
        var (model, plan, _, story, parts) = Story(0.025, 48000, "BA");
        Assert.Equal(24.925, parts[1].End, 6);
        double Source(double time) => story.SourceAt(time, true);
        Assert.True(model.SetExactRangeByDrag(9.996, 10, story.Duration(true), Source, true, plan.SampleRate, story));
        var range = Assert.IsType<TimeRange>(model.ExactRangeSource);
        Assert.Equal(24.925, range.End, 6);
        Assert.Equal(24.925 - Frame, range.Start, 6);
        Assert.True(model.SetExactRangeByDrag(0, 0.004, story.Duration(true), Source, true, plan.SampleRate, story));
        range = Assert.IsType<TimeRange>(model.ExactRangeSource);
        Assert.Equal(24.925, range.Start, 6);
        Assert.Equal(24.925 + Frame, range.End, 6);
    }

    [Fact]
    public void EscAfterAScrubRestoresAnOffGridOneFrameRangeExactly()
    {
        var (model, plan, _, story, parts) = Story(0.025, 48000, "BA");
        Assert.True(model.SetExactRangeByDrag(0, 0.004, story.Duration(true), time => story.SourceAt(time, true), true, plan.SampleRate, story));
        var saved = Assert.IsType<TimelineScrubRange>(model.CaptureScrubRange());
        var original = Assert.NotNull(model.ExactRangeSource);
        Assert.Equal(parts[0].Start, original.Start, 9);
        Assert.Equal(Frame, original.End - original.Start, 9);

        Assert.True(model.ClearExactRange());
        model.RestoreExactRange(saved);

        Assert.Equal(saved.Range, model.ExactRange);
        Assert.Equal(original, model.ExactRangeSource);
    }

    [Theory]
    [InlineData("trim")]
    [InlineData("undo")]
    [InlineData("scope")]
    public void EscDoesNotRestoreAnExactRangeAfterTheProjectChangesDuringAScrub(string change)
    {
        var (model, _, _) = TouchingReverseStory();
        void TrimFirstPart()
        {
            var part = model.ClipParts[0];
            Assert.True(model.SelectPart(part.Id));
            model.Nudge(Assert.Single(model.Clips), start: true, delta: 1);
            Assert.Equal(part.First + 1, model.ClipParts[0].First);
        }

        if (change == "undo") TrimFirstPart();
        Assert.True(model.SetExactRange(26.3, 27.2, 26.5));
        var saved = Assert.IsType<TimelineScrubRange>(model.CaptureScrubRange());
        Assert.True(model.ClearExactRange());

        if (change == "trim") TrimFirstPart();
        else if (change == "undo") model.Undo();
        else Assert.True(model.SetScope(null));
        Assert.NotSame(saved.Project, model.Project);
        model.RestoreExactRange(saved);

        Assert.Null(model.ExactRange);
    }

    /// <summary>Parts A (words 10–12), B (20–22) and C (30–32) play B, A, C: a word selection from A to C keeps B too, which plays first,
    /// so Play range starts at the story's start rather than at A.</summary>
    [Fact]
    public void PlayRangeForWordsAcrossReorderedPartsStartsWhereTheFirstOfThemPlays()
    {
        var model = Model();
        var story = model.Project.Edits.Clips[0] with
        {
            StartWordId = "t10", EndWordId = "t32", Parts = [new("B", "t20", "t22"), new("A", "t10", "t12"), new("C", "t30", "t32")]
        };
        model = new(model.Project with { Edits = model.Project.Edits with { Clips = [story], CutWordIds = [] } });
        model.Select(model.Index("t10")); model.Select(model.Index("t32"), true);
        var timeline = new RenderTimeline.Legacy(TimelineLayout.Plan(model));
        var play = Assert.IsType<(double Start, double Stop)>(EditorViewModel.TimelineRangePlayback(timeline, Assert.IsType<TimeRange>(model.TimelineActionRange)));
        Assert.Equal(0, play.Start, 9);
        Assert.Equal(timeline.MapEndTime(model.Words[model.Index("t32")].End), play.Stop, 9);
    }

    /// <summary>A story of the parts <paramref name="layout"/> names in play order (A is words 20–24, B 25–29, C 30–34, D 35–39),
    /// every word <paramref name="shift"/> s later, with <paramref name="rate"/> Hz audio; the parts' take ranges in play order.</summary>
    private static (EditorViewModel Model, EditPlan Plan, RenderTimeline Timeline, TimelineStory Story, TimeRange[] Parts) Story(double shift, int rate, string layout)
    {
        var model = Model(Enumerable.Range(0, 60).Select(word => ($"t{word}", word + shift, word + .8 + shift)).ToArray());
        var first = 20 + (layout.Min() - 'A') * 5;
        var clip = model.Project.Edits.Clips[0] with
        {
            StartWordId = $"t{first}", EndWordId = $"t{20 + (layout.Max() - 'A') * 5 + 4}",
            Parts = [.. layout.Select(id => new ClipPart(id.ToString(), $"t{20 + (id - 'A') * 5}", $"t{20 + (id - 'A') * 5 + 4}"))]
        };
        var source = model.Project.Media.Source;
        model = new(model.Project with
        {
            Media = model.Project.Media with { Source = source with { Audio = (source.Audio ?? new(rate, 2)) with { SampleRate = rate } } },
            Edits = model.Project.Edits with { Clips = [clip], CutWordIds = [] }
        });
        Assert.True(model.IsStoryClip);
        var plan = TimelineLayout.Plan(model);
        Assert.Equal(rate, plan.SampleRate);
        var timeline = new RenderTimeline.Legacy(plan);
        return (model, plan, timeline, new TimelineStory(model, plan, timeline),
            model.ClipParts.Select((part, index) => EditingAlgorithms.ClipTimes(model.Words, part.First, part.Last)).ToArray());
    }

    [Fact]
    public void PlayRangeIsDisabledWithItsReasonWhenNothingInTheRangePlays()
    {
        var model = Model();
        var played = 0;
        model.TimelineRangePlayRequested += (_, _) => played++;
        // Inside cut word 14, and words 14–15 selected: both cut, so nothing plays.
        model.SetExactRange(14.1, 14.7, 14.1);
        Assert.Equal(EditorViewModel.TimelinePlayRangeCutReason, model.TimelinePlayRangeReason);
        Assert.False(model.PlayTimelineRange());
        model.Select(model.Index("t14"));
        model.Select(model.Index("t15"), true);
        Assert.Equal(EditorViewModel.TimelinePlayRangeCutReason, model.TimelinePlayRangeReason);
        Assert.False(model.PlayTimelineRange());
        Assert.Equal(0, played);
        // A range that reaches a kept word plays.
        model.SetExactRange(14.1, 16.2, 14.1);
        Assert.Null(model.TimelinePlayRangeReason);
        Assert.True(model.PlayTimelineRange());
        Assert.Equal(1, played);
    }

    [Fact]
    public void ADisabledCutSelectionSaysWhy()
    {
        var model = Model();
        Assert.Equal(EditorViewModel.TimelineRangeHint, model.TimelineCutReason);
        // Word 14 is already cut.
        model.Select(model.Index("t14"));
        Assert.Equal(EditorViewModel.TimelineAlreadyCutReason, model.TimelineCutReason);
        Assert.False(model.TimelineCanCut);
        model.Select(model.Index("t16"));
        Assert.Null(model.TimelineCutReason);
        Assert.True(model.TimelineCanCut);
        model.SetExactRange(12.4, 17.06, 12.4);
        Assert.Equal(EditorViewModel.TimelineCutRangeReason, model.TimelineCutReason);
        Assert.False(model.TimelineCanCut);
        var readOnly = Model();
        readOnly.Select(readOnly.Index("t16"));
        readOnly.Busy = true;
        Assert.NotNull(readOnly.TimelineCutReason);
        Assert.False(readOnly.TimelineCanCut);
        // The edit bar's disabled Cut selection shows that reason as its tooltip and accessibility help.
        Assert.Contains("model => model.TimelineCutReason is null", EditBarSource, StringComparison.Ordinal);
        Assert.Contains("model => model.TimelineCutReason ?? CutHelp", EditBarSource, StringComparison.Ordinal);
    }

    // MARK: Word ticks

    [Fact]
    public void A1TicksWordEdgesOfTheScopeAndOnEditedOnlyTheWordsThatPlay()
    {
        var model = Model();
        static double Same(double time) => time;
        var (starts, ends) = model.TimelineWordEdges(12.5, 18.3, Same, Same, false);
        Assert.Equal([13, 14, 15, 16, 17, 18], starts);
        Assert.Equal(12.8, ends[0], 9);
        Assert.Equal(6, ends.Count);
        var plan = TimelineLayout.Plan(model);
        var edited = model.TimelineWordEdges(plan.MapTime(12.5), plan.MapTime(18.3), plan.MapTime, plan.SourceTime, true).Starts;
        Assert.Contains(plan.MapTime(16), edited);
        Assert.DoesNotContain(edited, time => Math.Abs(time - plan.MapTime(14)) < 1e-9);
        // Words outside the open clip get no ticks.
        Assert.Empty(model.TimelineWordEdges(0, 9.9, Same, Same, false).Starts);
    }

    /// <summary>Words 25–29 play first, then words 20–24: part 2 ends on the source sample part 1 starts on.</summary>
    private static (EditorViewModel Model, EditPlan Plan, RenderTimeline Timeline) TouchingReverseStory()
    {
        var model = Model();
        var clip = model.Project.Edits.Clips[0] with { StartWordId = "t20", EndWordId = "t29", Parts = [new("p1", "t25", "t29"), new("p2", "t20", "t24")] };
        model = new(model.Project with { Edits = model.Project.Edits with { Clips = [clip], CutWordIds = [] } });
        Assert.True(model.IsStoryClip);
        var plan = TimelineLayout.Plan(model);
        return (model, plan, new RenderTimeline.Legacy(plan));
    }

    private static (EditorViewModel Model, EditPlan Plan, RenderTimeline Timeline) TouchingNonAdjacentStory()
    {
        var model = Model(("t24", 24, 25));
        var clip = model.Project.Edits.Clips[0] with
        {
            StartWordId = "t20", EndWordId = "t44", Parts = [new("a", "t20", "t24"), new("c", "t40", "t44"), new("b", "t25", "t29")]
        };
        model = new(model.Project with { Edits = model.Project.Edits with { Clips = [clip], CutWordIds = [] } });
        var plan = TimelineLayout.Plan(model);
        return (model, plan, new RenderTimeline.Legacy(plan));
    }
    /// <summary>Where the page seeks the preview for a timeline seek (EditorPage.SeekSourceCoreAsync).</summary>
    private static double PageSeek(RenderTimeline timeline, (double Source, double? Edited) seek) =>
        seek.Edited is { } at ? Math.Clamp(at, 0, timeline.Duration) : timeline.MapTime(seek.Source);
    private static string AppRoot => Path.Combine(Path.GetDirectoryName(SharedResources.ResolveRoot())!, "apps", "windows", "src", "VoxClip.WinUI");
    private static string EditBarSource => File.ReadAllText(Path.Combine(AppRoot, "Controls", "TimelineView.EditBar.cs"));

    private static ClipEffect Effect(EditorViewModel model, string id) =>
        ClipEffect.Parse(model.Project.ClipEffects.Single(effect => effect.GetProperty("id").GetString() == id));

    private static Project Fixture() => ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));

    /// <summary>A 60-second, 30 fps take of 0.8-second words a second apart, with Clip 1 on words 10–29 and words 14 and 15 cut;
    /// <paramref name="timing"/> moves the words it names.</summary>
    private static EditorViewModel Model(params (string Id, double Start, double End)[] timing)
    {
        var project = Fixture();
        var words = Enumerable.Range(0, 60).Select(index => project.Transcript!.Words[0] with
            { Id = $"t{index}", Text = index % 10 == 9 ? "word." : "word", Start = index, End = index + 0.8, RawStart = index, RawEnd = index + 0.8 })
            .Select(word => timing.FirstOrDefault(entry => entry.Id == word.Id) is { Id: not null } moved
                ? word with { Start = moved.Start, End = moved.End, RawStart = moved.Start, RawEnd = moved.End } : word).ToArray();
        var source = project.Media.Source with { DurationSeconds = 60, Video = project.Media.Source.Video! with { FrameRate = 30 } };
        var clip = new ClipRange("clip-1", "t10", "t29", null, ClipOrigin.Manual, null, null, true);
        return new(project with
        {
            Media = project.Media with { Source = source },
            Transcript = project.Transcript! with { Words = words, DurationSeconds = 60 },
            Edits = project.Edits with { CutWordIds = ["t14", "t15"], CutPauseIds = [], Corrections = new Dictionary<string, string>(), Clips = [clip], ActiveClipId = clip.Id },
            Ai = project.Ai with { Results = [] }
        });
    }
}
#endif
