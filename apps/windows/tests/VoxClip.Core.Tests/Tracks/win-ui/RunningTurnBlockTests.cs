#if WIN_UI_TESTS
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using VoxClip.Core.Tests.Tracks.WinAi;
using Xunit;
using Project = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Ui.Tests;

/// <summary>Regression tests for #138: Export dialog Keep All and Export, Editor Undo/Redo, and the history merger wait
/// while a chat turn can publish, report the running-turn reason, work once the turn ends, and never discard receipts.</summary>
public sealed class RunningTurnBlockTests
{
    private static RawCompletion Completion(JsonNode payload, string model) => new(null, payload, model, new StopKind.Complete(), null, null);

    private static JsonNode DoneReply(string say = "Done.") =>
        JsonNode.Parse($$"""{"say":"{{say}}","calls":[],"done":true}""")!;

    private static Project FixtureProject() =>
        ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "projects", "clip-from-long-take.voxclip")));

    [Fact]
    public async Task OpenExportDialogBlocksKeepAllAndExportWhileATurnRuns()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var cutReply = JsonNode.Parse("""{"say":"Proposed a clip.","calls":[{"tool":"propose_timeline","args":{"newClip":{"kind":"stretch","title":"Copper"},"parts":[{"startWord":1,"endWord":3}],"reason":"Copper"}}],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(cutReply, model)),
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(DoneReply(), model);
            },
        });

        var editor = new EditorViewModel(FixtureProject());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        await chat.SendAsync("Cut one word.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        Assert.NotNull(editor.PendingExportLine);

        var targets = new ExportTarget[] { new ExportTarget.FullEdit() };
        var shapes = ExportDialogRouting.PendingAspects;
        // Dialog opened before the turn started: no blockers yet.
        Assert.Null(editor.PendingExportPublishReason);
        Assert.Empty(editor.VideoExportBlockers(targets, shapes));

        var notified = new List<string?>();
        editor.PropertyChanged += (_, args) => notified.Add(args.PropertyName);

        var running = chat.SendAsync("Read the clips.", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(chat.TurnCanPublish);
            Assert.Equal("Stop the running turn to export.", editor.PendingExportPublishReason);
            Assert.Contains(nameof(EditorViewModel.PendingExportPublishReason), notified);
            var blocker = Assert.Single(editor.VideoExportBlockers(targets, shapes));
            Assert.Equal("chat_running", blocker.Rule);
            Assert.Equal("Stop the running turn to export.", blocker.Reason);

            var rendered = false;
            Assert.False(await editor.TryStartVideoExportAsync(targets, shapes, () => { rendered = true; return Task.CompletedTask; }));
            Assert.False(rendered);
            Assert.NotNull(editor.PendingExportLine);
        }
        finally { release.TrySetResult(); }

        await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

        Assert.False(chat.TurnCanPublish);
        Assert.Null(editor.PendingExportPublishReason);
        Assert.Empty(editor.VideoExportBlockers(targets, shapes));
        var exportedAfter = false;
        Assert.True(await editor.TryStartVideoExportAsync(targets, shapes, () => { exportedAfter = true; return Task.CompletedTask; }));
        Assert.True(exportedAfter);
        Assert.Null(editor.PendingExportLine);

        // Verify ExportDialog and EditorPage wire PendingExportPublishReason so an already-open dialog updates live.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var dialog = File.ReadAllText(Path.Combine(winui, "Controls", "ExportDialog.cs"));
        Assert.Contains("PendingExportPublishReason", dialog);
        var shell = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.Shell.cs"));
        Assert.Contains("PendingExportPublishReason", shell);
        var page = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml.cs"));
        Assert.Contains("PendingExportPublishReason", page);
    }

    [Fact]
    public async Task EditorUndoAndRedoWaitForTheRunningTurnAndNeverDiscardReceipts()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var entered2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var cutReply = JsonNode.Parse("""{"say":"Proposed a clip.","calls":[{"tool":"propose_timeline","args":{"newClip":{"kind":"stretch","title":"Copper"},"parts":[{"startWord":1,"endWord":3}],"reason":"Copper"}}],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(cutReply, model)),
            async (_, model, token) =>
            {
                entered1.TrySetResult();
                await release1.Task.WaitAsync(token);
                return Completion(DoneReply(), model);
            },
            async (_, model, token) =>
            {
                entered2.TrySetResult();
                await release2.Task.WaitAsync(token);
                return Completion(DoneReply(), model);
            },
        });

        var editor = new EditorViewModel(FixtureProject());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        // Propose and Keep a chat turn (creates a Keep state that RestoreReview can roll back).
        await chat.SendAsync("Add a title.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var pendingTurn = Assert.Single(editor.Project.AgentThread!.Turns);
        Assert.True(pendingTurn.IsPending);
        var turnId = pendingTurn.Id;
        chat.Keep(turnId);
        Assert.False(editor.Project.AgentThread!.Turns.Single(turn => turn.Id == turnId).IsPending);

        // Record a paid charge receipt on the project (must NEVER be discarded by Undo or Redo).
        var charged = AgentOffers.RecordCharge(editor.Project, turnId, "Test charge", 0.15m, DateTimeOffset.UtcNow, chat.Mode);
        Assert.True(editor.ReplaceProject(charged, "Chat purchase", allowsUntranscribed: true));
        Assert.Equal(0.15m, AgentOffers.Spent(editor.Project));

        // Hand edit on top of the stack.
        var cutsBeforeHand = editor.Project.Edits.CutWordIds;
        Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cutsBeforeHand, "w13"] } }, "Cut word"));
        Assert.Contains("w13", editor.Project.Edits.CutWordIds);

        var notified = new List<string?>();
        editor.PropertyChanged += (_, args) => notified.Add(args.PropertyName);

        // Start turn 1 -> Undo & Redo must disable with running-turn reasons and refuse final commit.
        var run1 = chat.SendAsync("Read the clip.", ct);
        try
        {
            await entered1.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(chat.TurnCanPublish);
            Assert.Equal("Stop the running turn to undo.", editor.UndoReason);
            Assert.Equal("Stop the running turn to redo.", editor.RedoReason);
            Assert.False(editor.CanUndo);
            Assert.False(editor.CanRedo);
            Assert.Contains(nameof(EditorViewModel.CanUndo), notified);
            Assert.Contains(nameof(EditorViewModel.UndoReason), notified);

            editor.Undo();
            Assert.Contains("w13", editor.Project.Edits.CutWordIds);
            Assert.False(editor.Project.AgentThread!.Turns.Single(turn => turn.Id == turnId).IsPending);
            Assert.Equal(0.15m, AgentOffers.Spent(editor.Project));
        }
        finally { release1.TrySetResult(); }

        await run1.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

        // Turn ended -> Undo works again, and receipts survive undoing past the purchase and Keep steps.
        Assert.Null(editor.UndoReason);
        Assert.True(editor.CanUndo);
        editor.Undo();
        Assert.DoesNotContain("w13", editor.Project.Edits.CutWordIds);
        Assert.Equal(0.15m, AgentOffers.Spent(editor.Project));

        // Undo past the Chat purchase step itself -> receipt MUST still survive.
        editor.Undo();
        Assert.Equal(0.15m, AgentOffers.Spent(editor.Project));

        // Start turn 2 while Redo is available -> Redo must be blocked with running-turn reason.
        Assert.True(editor.CanRedo);
        var run2 = chat.SendAsync("Read again.", ct);
        try
        {
            await entered2.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(chat.TurnCanPublish);
            Assert.Equal("Stop the running turn to redo.", editor.RedoReason);
            Assert.False(editor.CanRedo);

            var beforeBlockedRedo = editor.Project;
            editor.Redo();
            Assert.Equal(beforeBlockedRedo.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
            Assert.Equal(0.15m, AgentOffers.Spent(editor.Project));
        }
        finally { release2.TrySetResult(); }

        await run2.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

        // Turn 2 ended -> Redo works again and receipt stays intact.
        Assert.Null(editor.RedoReason);
        Assert.True(editor.CanRedo);
        editor.Redo();
        editor.Redo();
        Assert.Contains("w13", editor.Project.Edits.CutWordIds);
        Assert.Equal(0.15m, AgentOffers.Spent(editor.Project));

        // Verify EditorPage wires UndoReason and RedoReason to the Undo/Redo commands.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var shell = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.Shell.cs"));
        Assert.Contains("ViewModel.UndoReason", shell);
        Assert.Contains("ViewModel.RedoReason", shell);
        var xaml = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml"));
        Assert.Contains("x:Name=\"UndoCommand\"", xaml);
        Assert.Contains("x:Name=\"RedoCommand\"", xaml);
    }
}
#endif
