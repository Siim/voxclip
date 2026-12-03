#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class AccessibilityMonitorTests
{
    [Fact]
    public void PendingCorrectionNamesItsAgentAndSeeksTheAffectedWord()
    {
        var editor = ClipSemanticsTests.RecordingStory();
        var basis = editor.Project;
        var word = editor.Words[^1];
        var corrected = basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string>(basis.Edits.Corrections) { [word.Id] = "amended" } } };
        var change = AgentTurns.Change(basis, corrected, "spelling", "Spelling", "Correct spelling")!;
        var turn = new AgentTurn("turn", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Correct spelling", []), "codex", "fixture", "Spelling", [], AgentTurnState.Pending, [change], [], []);
        var project = AgentTurns.Record(turn, corrected, "thread");
        var entry = Assert.Single(AgentProposalChange.Pending(project));
        Assert.Equal("Spelling, pending, from Codex", entry.Hint);
        Assert.Equal(word.Start, entry.FirstSpeechSource(editor.State));
        Assert.Equal("Codex", AgentProposalChange.Words(project)[word.Id].Agent);
        Assert.Empty(AgentProposalChange.Words(AgentTurns.KeepAll(project)));
    }

    [Fact]
    public void ChatAnnouncesTheCurrentModeAndContextChangesOnlyWhenTheyHappen()
    {
        var project = ClipSemanticsTests.RecordingStory().Project;
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        var announcements = new List<AgentChatAnnouncement>();
        chat.Announced += (_, announcement) => announcements.Add(announcement);
        var context = new AgentContext(AgentContextKind.LaneItem, ItemId: "music-1", ItemKind: "music");

        Assert.True(chat.SetMode(AgentMode.Claude));
        chat.AttachSelection([context], adding: true);
        chat.AttachSelection([context], adding: true);
        chat.Refresh();
        chat.Remove(context);
        var mention = new AgentContext(AgentContextKind.Panel, Panel: "music");
        chat.Attach(mention);
        chat.Attach(mention);

        Assert.Equal(new AgentChatAnnouncement[] { new("Mode: Claude does it all.", "chat.mode"), new("Attached: Music.", "chat.context"),
            new("Removed Music.", "chat.context"), new("Attached: Music.", "chat.context") }, announcements);
    }

    [Fact]
    public void NarratorHearsTheVersionCountAndTheResultsOfLineEdits()
    {
        var model = ClipSemanticsTests.RecordingReference();
        var announcements = new List<string>();
        model.Announcement += (_, message) => announcements.Add(message);
        Assert.True(model.StartFromRecording(model.RecordingRegions[0].Key));
        var opening = Assert.Single(model.RecordingClipLines, line => line.FirstId == "w1");
        Assert.True(model.OpenRecordingVersions(opening));
        Assert.True(model.UseRecordingLineVersion(opening, Assert.Single(opening.Alternatives).Key));
        var solo = Assert.Single(model.OtherRecordingLines, run => run.StartWordId == "r2.w18");
        Assert.True(model.InsertRecordingLine(solo));
        Assert.Equal(["Clip 1 made from 0007, 2 parts, 1 restart left out", "Line 1, 1 other version, in 0010",
            "Line 1 now uses 0010's version · part 1 split", "Part 4 added from 0010, after “…my personal time tracker”"], announcements);
    }

    [Fact]
    public void NarratorHearsTheRecordingOnSwitchAndOutlineSelection()
    {
        var model = ClipSemanticsTests.RecordingStory();
        var announcements = new List<string>();
        model.Announcement += (_, message) => announcements.Add(message);
        Assert.Equal(RecordingViewKind.PlayOrder, model.TranscriptRecordingView.Kind);
        Assert.StartsWith("1 · 0010 · ", model.Paragraphs[0].RecordingHeading);
        Assert.True(model.ChooseRecordingShortcut(1));
        Assert.True(model.SelectPart("first"));
        Assert.Equal(["Showing recording 0007, 1 of 2", "Showing recording 0010, 2 of 2"], announcements);
        Assert.Equal(model.Index("r2.w1"), model.Paragraphs[0].StartIndex);
    }

    [Fact]
    public void NarratorHearsTheRecordingAndPositionForAddedAndMovedParts()
    {
        var model = ClipSemanticsTests.RecordingOpening();
        var announcements = new List<string>();
        model.Announcement += (_, message) => announcements.Add(message);
        Assert.True(model.SelectPart("clip-opening"));
        Assert.True(model.PickPartFrom(model.RecordingRegions[1].Key));
        model.Select(model.Index("r2.w18"));
        Assert.True(model.AddSelectionAsPart());
        Assert.True(model.MovePart(model.ClipParts[1].Id, 0));
        Assert.Equal(["Showing recording 0010, 2 of 2", "Part 2 added from 0010, after part 1", "Part 2 moved to 1 of 2"], announcements);
    }

    [Fact]
    public void TimelineNarratorNamesItemAndUsesWordOrdinalsAtBothEdges()
    {
        TimedWord[] words = [Word(0, "the"), Word(1, "next"), Word(2, "word")];
        var item = new TimelineItem(new(TimelineItemType.Effect, "title"), "title", TimelineLane.T1, 0, null, .5,
            [new(.5, 1.4)], [new(.5, 1.4)], false, null, [], null);
        Assert.Equal("Title, The trick, 0:00.5 to 0:01.4, selected", TimelineItemEditing.Label(item, new("The trick"), .5, 1.4, true));
        Assert.Equal(1, TimelineItemEditing.WordStepValue(words, .5, TimelineEdge.Start));
        Assert.Equal(2, TimelineItemEditing.WordStepValue(words, 1.4, TimelineEdge.End));
        Assert.Equal("Split: B. Duplicate: Ctrl+D. Delete: Delete. Trim to playhead: Ctrl+Shift+[ or ].", TimelineItemEditing.Help);
        static TimedWord Word(int index, string text) => new($"word-{index}", text, WordKind.Word, index * .5, index * .5 + .4, null, null, null, null, TimingSource.Native);
    }

    [Fact]
    public void TimelineItemsAndEdgesExposeNativeSelectionAndRangePatterns()
    {
        var app = Path.Combine(Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!, "apps/windows/src/VoxClip.WinUI/Controls");
        Assert.Contains("RangePeer(owner), ISelectionItemProvider", File.ReadAllText(Path.Combine(app, "TimelineItemControl.cs")));
        Assert.Contains("IRangeValueProvider", File.ReadAllText(Path.Combine(app, "TimelineRangeControl.cs")));
        var bar = File.ReadAllText(Path.Combine(app, "TimelineView.ItemBar.cs"));
        Assert.Contains("(start, TimelineEdge.Start), (end, TimelineEdge.End)", bar);
        Assert.Contains("TimelineItemEditing.Help", bar);
        Assert.Contains("new(0, Math.Max(0, model.Words.Count - 1), index, 1", bar);
    }
    [Fact]
    public void WindowNotificationsDispatchAndDisposeWithoutStaticSubscriptions()
    {
        var queued = new Queue<Action>();
        var current = AccessibilitySnapshot.Default;
        var published = new List<AccessibilitySnapshot>();
        Action? notification = null;
        var removed = 0;
        using var monitor = new AccessibilityMonitor(queued.Enqueue, () => current, published.Add, exception => throw exception);
        monitor.Start(changed => { notification = changed; return () => removed++; });
        Assert.Single(published);
        current = new(new(false, false, true), "High Contrast Black");
        notification!();
        Assert.Single(published);
        queued.Dequeue()();
        Assert.Equal(current, published[^1]);
        notification();
        monitor.Dispose();
        queued.Dequeue()();
        Assert.Equal(2, published.Count);
        Assert.Equal(1, removed);
        monitor.Dispose();
        Assert.Equal(1, removed);
    }

    [Fact]
    public void SubscriptionAndReadFailuresKeepTheLastSnapshotAndOtherSubscriptions()
    {
        var current = AccessibilitySnapshot.Default;
        var saved = current;
        var failures = new List<Exception>();
        var readFails = false;
        var removed = 0;
        Action? notification = null;
        using var monitor = new AccessibilityMonitor(action => action(),
            () => readFails ? throw new InvalidOperationException() : current, value => saved = value, failures.Add);
        monitor.Start(_ => throw new InvalidOperationException(), changed => { notification = changed; return () => removed++; });
        Assert.Single(failures);
        readFails = true;
        notification!();
        Assert.Equal(current, saved);
        Assert.Equal(2, failures.Count);
        readFails = false;
        current = new(new(true, true, true), "High Contrast White");
        notification();
        Assert.Equal(current, saved);
        monitor.Dispose();
        Assert.Equal(1, removed);
    }

    [Fact]
    public void ThemeSettingsAndEffectsAreOwnedByTheMainWindow()
    {
        var app = Path.Combine(Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!, "apps/windows/src/VoxClip.WinUI");
        var ui = File.ReadAllText(Path.Combine(app, "Controls/Ui.cs"));
        Assert.DoesNotContain("static Ui()", ui);
        Assert.DoesNotContain("AccessibilitySettings", ui);
        Assert.Contains("theme = ThemeSettings.CreateForWindowId(window)", File.ReadAllText(Path.Combine(app, "Services/WindowEffects.cs")));
        var window = File.ReadAllText(Path.Combine(app, "MainWindow.xaml.cs"));
        Assert.Contains("effects = new WindowEffects(AppWindow.Id, DispatcherQueue)", window);
        Assert.Contains("effects.Dispose()", window);
    }
}
#endif
