#if WIN_UI_TESTS
using System.Text.Json.Nodes;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Tests.Tracks.WinAi;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinUi;

/// <summary>#113: the learning line under an agent turn and Settings → Learnings.</summary>
public sealed class LearningsSettingsTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    private sealed record Fixture(string Root, Project Project, AgentChatViewModel Chat, LearningsSettingsModel Model, Learning Learning) : IDisposable
    {
        public void Dispose()
        {
            Chat.DetachLearnings();
            if (Directory.Exists(Root)) Directory.Delete(Root, true);
        }
    }

    private static Fixture Open(bool? usesApiKey = false, params JsonNode[] edits)
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var thread = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/learnings/project.voxclip")).AgentThread;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")) with { AgentThread = thread };
        var store = new LearningsStore(root);
        var offer = AgentLearning.Offer.Create("Keep music at least 12 dB under my voice.", "music-bed", [
            new(LearningEvidenceKind.Said, "t1", null, "From now on keep the music at least 12 dB under my voice."),
            new(LearningEvidenceKind.Undid, "t2", "t2-c1", "Music · louder bed")])!;
        var learning = store.Add(offer, project.Id, "t1", "claude-code", "fixture", DateTimeOffset.UtcNow);
        var queue = new Queue<JsonNode>(edits);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            Assert.Equal("learn-into-skill-v1", request.Tag);
            return Task.FromResult(new RawCompletion(null, queue.Dequeue().DeepClone().AsObject(), model, new StopKind.Complete(), null, null));
        });
        var model = new LearningsSettingsModel(store, FixtureLoader.SharedRoot) { Connector = _ => connector };
        model.Reload();
        // The project's chat offers the rule's connector, so a priced rule is drafted on its own binding (#112).
        var chat = new AgentChatViewModel(() => project, (_, _) => false)
        {
            Provider = new(ConnectorId.ClaudeCode, "Claude Code", usesApiKey == true ? "billed to your key" : "on your plan", UsesApiKey: usesApiKey),
            ConnectorBinding = (id, name) => new AgentChatBinding(id, name),
        };
        chat.AttachLearnings(model);
        return new(root, project, chat, model, learning);
    }

    [Fact]
    public void TheLineUnderTheTurnReviewsDeclinesAndUndoes()
    {
        using var fixture = Open();
        var row = fixture.Chat.Turns.Single(item => item.Turn.Id == "t1");
        var line = Assert.IsType<AgentLearningLine>(row.Learning);
        Assert.Equal("💡 Learned for music-bed: “Keep music at least 12 dB under my voice.”", line.Text);
        Assert.Equal("Learned for music-bed: Keep music at least 12 dB under my voice.", line.AccessibleName);
        Assert.Null(fixture.Chat.Turns.Single(item => item.Turn.Id == "t2").Learning);

        string? reviewed = null;
        fixture.Chat.ReviewLearning = id => reviewed = id;
        fixture.Chat.OpenLearning(line.Id);
        Assert.Equal((fixture.Learning.Id, fixture.Learning.Id), (reviewed, fixture.Model.Focused));

        fixture.Chat.DeclineLearning(line.Id);
        var declined = Assert.IsType<AgentLearningLine>(fixture.Chat.Turns.Single(item => item.Turn.Id == "t1").Learning);
        Assert.True(declined.ShowsDeclined);
        fixture.Chat.UndoDeclineLearning(line.Id);
        Assert.False(fixture.Chat.Turns.Single(item => item.Turn.Id == "t1").Learning!.ShowsDeclined);
        Assert.Equal(LearningState.Offered, fixture.Model.Learnings.Single().State);

        fixture.Model.Decline(line.Id);
        fixture.Chat.Refresh();
        Assert.Null(fixture.Chat.Turns.Single(item => item.Turn.Id == "t1").Learning);
        Assert.DoesNotContain(fixture.Learning.Rule, ProjectSerialization.Serialize(fixture.Project));
    }

    [Fact]
    public void ReopeningAProjectShowsItsOffersAtOnce()
    {
        using var fixture = Open();
        // A fresh app session: the shared model has read nothing yet when the project's chat attaches.
        var model = new LearningsSettingsModel(fixture.Model.Store, FixtureLoader.SharedRoot);
        var chat = new AgentChatViewModel(() => fixture.Project, (_, _) => false);
        try
        {
            chat.AttachLearnings(model);
            Assert.Equal("Learnings 1", model.TabTitle);
            var line = Assert.IsType<AgentLearningLine>(chat.Turns.Single(item => item.Turn.Id == "t1").Learning);
            Assert.Equal(fixture.Learning.Id, line.Id);
        }
        finally { chat.DetachLearnings(); }
    }

    [Fact]
    public void RuleEditsAndNewOffersLeaveEachRowInPlace()
    {
        using var fixture = Open();
        var changes = 0;
        fixture.Model.Changed += () => changes++;
        var shown = fixture.Model.RowState(fixture.Learning);
        // Leaving the rule box with the same text saves nothing and refreshes nothing.
        Assert.False(fixture.Model.Reword(fixture.Learning.Id, $"  {fixture.Learning.Rule} "));
        Assert.Equal(0, changes);
        // A changed rule is saved, and the row keeps its status and actions (so Approve stays the click target).
        Assert.True(fixture.Model.Reword(fixture.Learning.Id, "Keep music at least 15 dB under my voice."));
        var reworded = fixture.Model.Learnings.Single();
        Assert.Equal("Keep music at least 15 dB under my voice.", reworded.Rule);
        Assert.Equal(shown, fixture.Model.RowState(reworded));
        // A new offer for another turn adds a row and leaves this one as it was.
        var offer = AgentLearning.Offer.Create("Keep captions short.", "captions", [new(LearningEvidenceKind.Said, "t1", null, "Keep captions short.")])!;
        fixture.Model.Store.Add(offer, fixture.Project.Id, "t1", "claude-code", "fixture", DateTimeOffset.UtcNow);
        fixture.Model.Reload();
        Assert.Equal(shown, fixture.Model.RowState(fixture.Model.Learnings.Single(item => item.Id == fixture.Learning.Id)));
    }

    /// <summary>
    /// N6: a row's parts are keyed. Leaving the rule box with corrected text clears the error, and the row updates in place: the Approve
    /// button the creator is clicking is the same instance.
    /// </summary>
    [Fact]
    public void ClearingAnErrorKeepsTheSameApproveButton()
    {
        using var fixture = Open();
        var details = new List<object>();
        var parts = new Dictionary<string, object>();
        var buttons = new List<object>();
        var buttonParts = new Dictionary<string, object>();
        void Show(LearningRowState state)
        {
            KeyedParts.Reconcile(details, parts, LearningsSettingsModel.DetailKeys(state), _ => new object(), (_, _) => { });
            KeyedParts.Reconcile(buttons, buttonParts, LearningsSettingsModel.ButtonKeys(state), _ => new object(), (_, _) => { });
        }
        // Enter on a two-sentence rule shows an error.
        fixture.Model.Reword(fixture.Learning.Id, "Use Roboto. Never use Arial.");
        var failed = fixture.Model.RowState(fixture.Model.Learnings.Single());
        Assert.NotNull(failed.Error);
        Show(failed);
        var approve = buttonParts["approve"];
        var row = parts["buttons"];
        // Leaving the box saves the corrected rule, which clears the error.
        fixture.Model.Reword(fixture.Learning.Id, "Use Roboto for captions.");
        var cleared = fixture.Model.RowState(fixture.Model.Learnings.Single());
        Assert.Null(cleared.Error);
        Show(cleared);
        Assert.Same(approve, buttonParts["approve"]);
        Assert.Same(row, parts["buttons"]);
        Assert.Equal(LearningsSettingsModel.DetailKeys(cleared), details.Select(part => parts.Single(item => ReferenceEquals(item.Value, part)).Key));
    }

    /// <summary>
    /// P3: evidence parts are keyed by each record's index and kind, never by its text. A learning whose only evidence is a two-line
    /// message builds one part, shown on one line, and keeps it when the row updates.
    /// </summary>
    [Fact]
    public void ATwoLineMessageIsOneEvidencePart()
    {
        using var fixture = Open();
        var model = fixture.Model;
        var offer = AgentLearning.Offer.Create("Keep the music low.", "music-bed",
            [new(LearningEvidenceKind.Said, "t1", null, "Keep the music low.\nAnd no drums under my voice.")])!;
        var id = model.Store.Add(offer, fixture.Project.Id, "t1", "claude-code", "fixture", DateTimeOffset.UtcNow).Id;
        model.Reload();
        IReadOnlyList<string> Parts() => [.. LearningsSettingsModel.DetailKeys(model.RowState(model.Learnings.Single(item => item.Id == id)))
            .Where(key => key.StartsWith("evidence:", StringComparison.Ordinal))];
        var parts = Parts();
        var learning = model.Learnings.Single(item => item.Id == id);
        Assert.Equal([learning.Evidence[0]], parts.Select(key => LearningsSettingsModel.EvidenceAt(learning, key)));
        Assert.Equal("You said: “Keep the music low. And no drums under my voice.”", LearningsSettingsModel.EvidenceLabel(learning.Evidence[0]));
        Assert.Equal(model.RowState(learning), model.RowState(model.Learnings.Single(item => item.Id == id)));

        Assert.True(model.Reword(id, "Keep the music quiet."));
        Assert.False(model.RowErrors.ContainsKey(id));
        Assert.Equal(parts, Parts());
    }

    /// <summary>
    /// P1: leaving the rule box queues its save with the pane's lifetime and the row's id. Switching Settings tabs (or closing the window)
    /// ends that lifetime before the queued save runs: it then writes nothing, shows no error and keeps the price shown. A save for a
    /// row that's gone does nothing either; a live pane saves.
    /// </summary>
    [Fact]
    public async Task AQueuedSaveFromAClosedPaneDoesNothing()
    {
        using var fixture = Open(usesApiKey: true);
        var model = fixture.Model;
        var id = fixture.Learning.Id;
        model.Connector = _ => new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>(), authMethod: "api_key");
        model.Register(fixture.Project.Id, new PricedChat());
        await model.ApproveAsync(fixture.Learning, Cancellation);
        Assert.NotNull(model.Quote);

        using var switchedAway = new CancellationTokenSource();
        switchedAway.Cancel();
        Assert.False(model.RewordQueued(id, "Use Roboto. Never use Arial.", switchedAway.Token));
        Assert.False(model.RewordQueued(id, "Keep the music quiet.", switchedAway.Token));
        Assert.Equal(fixture.Learning.Rule, model.Learnings.Single().Rule);
        Assert.Empty(model.RowErrors);
        Assert.NotNull(model.Quote);

        using var open = new CancellationTokenSource();
        Assert.False(model.RewordQueued("gone", "Keep the music quiet.", open.Token));
        Assert.Empty(model.RowErrors);
        Assert.True(model.RewordQueued(id, "Keep the music quiet.", open.Token));
        Assert.Equal("Keep the music quiet.", model.Learnings.Single().Rule);
        Assert.Null(model.Quote);
    }

    [Fact]
    public void ALongRuleKeepsItsFullTextInTheToolTipAndName()
    {
        using var fixture = Open();
        var rule = "Keep music at least 12 dB under my voice " + new string('a', 150) + ".";
        Assert.True(fixture.Model.Reword(fixture.Learning.Id, rule));
        var line = Assert.IsType<AgentLearningLine>(fixture.Chat.Turns.Single(item => item.Turn.Id == "t1").Learning);
        // At the 420 px chat minimum the visible text wraps and trims; the tooltip and Narrator get all of it.
        Assert.Equal($"Learned for music-bed: {rule}", line.ToolTip);
        Assert.Equal(line.ToolTip, line.AccessibleName);
    }

    [Fact]
    public void TheLearningsTabShowsRowsBadgeAndEvidence()
    {
        using var fixture = Open();
        var model = fixture.Model;
        Assert.Equal(("Learnings 1", "Learnings, 1 new"), (model.TabTitle, model.TabName));
        Assert.Contains("music-bed", model.SkillNames);
        Assert.Contains("captions", model.SkillNames);
        Assert.Same(fixture.Chat, model.OpenChat(fixture.Project.Id));
        Assert.Equal(["You said: “From now on keep the music at least 12 dB under my voice.”", "You undid: Music · louder bed"],
            fixture.Learning.Evidence.Select(LearningsSettingsModel.EvidenceLabel));
        Assert.True(((ILearningsChat)fixture.Chat).RevealChange("t2", "t2-c1"));
        Assert.False(((ILearningsChat)fixture.Chat).RevealChange("t2", "missing"));

        model.Reword(fixture.Learning.Id, "  Keep music at least 15 dB under my voice. ");
        Assert.Equal("Keep music at least 15 dB under my voice.", model.Learnings.Single().Rule);
        model.Reword(fixture.Learning.Id, new string('x', 201));
        Assert.True(model.RowErrors.ContainsKey(fixture.Learning.Id));
        model.Retarget(fixture.Learning.Id, "captions");
        Assert.Equal("captions", model.Learnings.Single().Skill);
        Assert.False(model.RowErrors.ContainsKey(fixture.Learning.Id));
        model.Decline(fixture.Learning.Id);
        Assert.Equal(("Learnings", 0), (model.TabTitle, model.OfferedCount));
        Assert.Equal("Declined.", LearningsSettingsModel.StatusText(model.Learnings.Single()));

        fixture.Chat.DetachLearnings();
        Assert.Null(model.OpenChat(fixture.Project.Id));
    }

    [Fact]
    public async Task ApproveWorksTheRuleIntoTheSkillOrSaysWhyNot()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open(false, replay["notSaved"]!["edit"]!, replay["approve"]!["edit"]!);
        var model = fixture.Model;
        Assert.Null(model.ApproveReason(fixture.Learning));
        await model.ApproveAsync(fixture.Learning, Cancellation);
        Assert.Equal(LearningState.NotSaved, model.Learnings.Single().State);
        Assert.Equal($"Not saved. {replay["notSaved"]!["reason"]!.GetValue<string>()}", LearningsSettingsModel.StatusText(model.Learnings.Single()));
        await model.ApproveAsync(model.Learnings.Single(), Cancellation);
        Assert.Equal(LearningState.Approved, model.Learnings.Single().State);
        var skills = new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root);
        var recipe = skills.Library().Entries.Single(entry => entry.Name == "music-bed");
        Assert.True(recipe.IsOverride);
        Assert.Contains(replay["approve"]!["expectedContains"]!.GetValue<string>(), recipe.Markdown);
        Assert.Single(skills.History("music-bed"));
        Assert.NotNull(model.ApproveReason(model.Learnings.Single()));
        var approved = model.Learnings.Single();
        Assert.Equal((2, "Keep music at least 12 dB under my voice"), (approved.Version, approved.Passage));
        // Frame 7: the skill editor marks the learned passage beside its line, and Narrator reads it.
        var editor = new SkillsSettingsModel();
        editor.Load(skills);
        editor.Open("music-bed");
        var note = Assert.Single(editor.LearnedNotes(model.Learnings));
        Assert.EndsWith("Keep music at least 12 dB under my voice  ← learned, approved today", note.Text);
        Assert.EndsWith("Keep music at least 12 dB under my voice Learned, approved today.", note.Spoken);
    }

    /// <summary>N9: the editor's note sits on the line the approval changed, not on an earlier copy of the same text.</summary>
    [Fact]
    public async Task TheEditorNoteSitsWhereTheApprovalChangedTheSkill()
    {
        var edit = new JsonObject { ["replace"] = new JsonArray(new JsonObject { ["old"] = "Lift the bed.", ["new"] = "Duck the bed." }), ["append"] = null };
        using var fixture = Open(false, edit);
        var skills = new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root);
        var shipped = skills.Library().Entries.Single(entry => entry.Name == "music-bed").Markdown;
        var header = string.Join("---\n", shipped.Split("---\n").Take(2)) + "---\n";
        skills.Save(header + "## Intro\nDuck the bed.\n## Outro\nLift the bed.\n", editing: "music-bed");
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        Assert.Equal(LearningState.Approved, fixture.Model.Learnings.Single().State);
        var editor = new SkillsSettingsModel();
        editor.Load(skills);
        editor.Open("music-bed");
        Assert.Equal(["Line 9: Duck the bed.  ← learned, approved today"], editor.LearnedNotes(fixture.Model.Learnings).Select(note => note.Text));
    }

    private sealed class PricedChat(Action<string, string, string, decimal>? record = null, ILearningsChat? owner = null) : ILearningsChat
    {
        public MakeItBudget? Cap { get; set; } = new(5m);
        public List<decimal> Charges { get; } = [];
        public bool IsRunning => false;
        public bool KeyApproved(AgentChatBinding? binding) => true;
        public AgentChatBinding? RequestBinding(string connector, string model) => new(ConnectorId.ClaudeCode, model);
        public Task<JsonObject> SendEditAsync(AgentSkillDraft.Prepared prepared, AgentSkillDraft.Dispatch dispatch, CancellationToken ct) =>
            prepared.SendEditAsync(true, ct, dispatch, keyApproved: true);
        public bool RevealChange(string turnId, string changeId) => false;
        public void RecordCharge(string projectId, string turnId, string skill, decimal amount)
        {
            if (closed) return;
            Charges.Add(amount);
            record?.Invoke(projectId, turnId, skill, amount);
        }

        // The chat's charge hold, as AgentChatViewModel keeps it (r24 D3).
        private readonly List<(AgentSkillDraft.Dispatch Dispatch, Action Capture, Action Withdrawn)> held = [];
        private bool closed;
        public object? HoldCharge(AgentSkillDraft.Dispatch dispatch, Action capture, Action withdrawn)
        {
            if (owner != null) return owner.HoldCharge(dispatch, capture, withdrawn);
            if (closed) return null;
            var charge = (dispatch, capture, withdrawn);
            held.Add(charge);
            return charge;
        }
        public void ReleaseCharge(object charge)
        {
            if (owner != null) owner.ReleaseCharge(charge);
            else held.Remove(((AgentSkillDraft.Dispatch, Action, Action))charge);
        }
        public void Close()
        {
            foreach (var charge in held.ToArray())
                if (charge.Dispatch.Withdraw()) charge.Withdrawn(); else charge.Capture();
            held.Clear();
            closed = true;
        }
    }

    /// <summary>r24 D3 (TEARDOWN1): the project closes between a priced Approve and the request going out. The request is
    /// withdrawn and never goes out: nothing is charged, no receipt is owed, and the learning says why it wasn't sent.</summary>
    [Fact]
    public async Task ClosingTheProjectBeforeAPricedApproveGoesOutWithdrawsIt()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open(usesApiKey: true);
        var probing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sent = false;
        var billed = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (request, model, _) =>
            {
                // The connector's own wait before anything goes out, which ignores cancellation.
                probing.TrySetResult();
                await release.Task;
                if (request.SkillDraftDispatch?.BeginSend() == false) throw new OperationCanceledException();
                request.SkillDraftDispatch?.MarkSent();
                sent = true;
                return Edit(replay["approve"]!["edit"]!, model);
            },
        }, authMethod: "api_key");
        fixture.Model.Connector = _ => billed;
        var priced = new PricedChat();
        fixture.Model.Register(fixture.Project.Id, priced);
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        var confirming = fixture.Model.ConfirmQuoteAsync(Cancellation);
        await probing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        priced.Close();
        release.TrySetResult();
        await confirming.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.False(sent);
        Assert.Empty(priced.Charges);
        var learning = fixture.Model.Learnings.Single();
        Assert.Equal(LearningState.NotSaved, learning.State);
        Assert.Equal(LearningsSettingsModel.ClosedBeforeSent, learning.Reason);
    }

    /// <summary>r24 D3: the chat settles its held charges when its page closes. One that hasn't started going out is withdrawn;
    /// one already going out is captured while the page is still here. Afterwards the closed chat holds nothing and records
    /// nothing.</summary>
    [Fact]
    public void ClosingTheChatSettlesItsHeldCharges()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        ILearningsChat learnings = chat;
        var settled = new List<string>();
        var idle = new AgentSkillDraft.Dispatch();
        var going = new AgentSkillDraft.Dispatch();
        Assert.True(going.BeginSend());
        Assert.NotNull(learnings.HoldCharge(idle, () => settled.Add("idle captured"), () => settled.Add("idle withdrawn")));
        Assert.NotNull(learnings.HoldCharge(going, () => settled.Add("going captured"), () => settled.Add("going withdrawn")));
        chat.CloseSession();
        Assert.Equal(["idle withdrawn"], settled);
        going.MarkSent();
        Assert.Equal(["idle withdrawn", "going captured"], settled);
        Assert.True(idle.WasWithdrawn && !idle.BeginSend());
        Assert.Null(learnings.HoldCharge(new AgentSkillDraft.Dispatch(), () => settled.Add("late"), () => settled.Add("late")));
        var before = project;
        learnings.RecordCharge(project.Id, "t1", "music-bed", 0.03m);
        Assert.Same(before, project);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task LeaveWaitsForLearningLaunch(bool started)
    {
        using var fixture = Open(usesApiKey: true);
        var editor = new EditorViewModel(fixture.Project);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Chat = chat;
        var priced = new PricedChat(((ILearningsChat)chat).RecordCharge, chat) { Cap = editor.VideoSpendBudget };
        fixture.Model.Register(fixture.Project.Id, priced);
        var launch = new TaskCompletionSource<AgentSkillDraft.Dispatch>(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (request, model, _) =>
            {
                var dispatch = request.SkillDraftDispatch!;
                Assert.True(dispatch.BeginSend());
                launch.SetResult(dispatch);
                await release.Task.WaitAsync(Cancellation);
                if (!started) { dispatch.FailedToStart(); throw new IOException("Launch failed"); }
                dispatch.MarkSent();
                return Edit(JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!["approve"]!["edit"]!, model);
            },
        }, ConnectorId.ClaudeCode, authMethod: "api_key");
        fixture.Model.Connector = _ => connector;
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        var price = fixture.Model.Quote!.Value.Prepared.MaximumUsd!.Value;
        var cap = editor.VideoSpendBudget.Remaining;
        var confirming = fixture.Model.ConfirmQuoteAsync(Cancellation);
        var dispatch = await launch.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Project? saved = null;
        var leaving = new ProjectLeaveBoundary(editor).BeginAsync(() => { saved = editor.Project; return Task.CompletedTask; });
        var savedEarly = saved != null;
        release.SetResult();
        await Task.WhenAll(confirming, leaving).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.NotNull(saved);
        static int Receipts(Project project) => (project.AgentThread?.Turns ?? []).SelectMany(turn => turn.Events).Count(item => item.Kind == AgentEventKind.Bought);
        Assert.Equal(Receipts(fixture.Project) + (started ? 1 : 0), Receipts(saved));
        Assert.False(savedEarly);
        Assert.Equal(cap - (started ? price : 0), editor.VideoSpendBudget.Remaining);
        Assert.Equal(!started, dispatch.WasWithdrawn);
        if (!started) Assert.Equal(LearningsSettingsModel.ClosedBeforeSent, fixture.Model.Learnings.Single().Reason);
    }

    /// <summary>r25 E2 (JJ3): the main window switches from A to B while A's priced Approve is going out. The leave boundary
    /// settles A's charge before A's last save, so A's saved file holds its receipt exactly once. Nothing written after it
    /// reaches A again or B: a receipt only goes to the project it names, and never to a leaving one, and Approve for A
    /// waits with the reason.</summary>
    [Fact]
    public async Task AProjectSwitchSettlesALearningsChargeIntoItsOwnFileOnce()
    {
        var a = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var b = a with { Id = a.Id + "-b" };
        var editorA = new EditorViewModel(a);
        var chatA = new AgentChatViewModel(() => editorA.Project, editorA.ReplaceChatProject) { WorkspaceEditor = editorA };
        editorA.Chat = chatA;
        ILearningsChat learnings = chatA;
        static int Receipts(Project project) => (project.AgentThread?.Turns ?? []).SelectMany(turn => turn.Events).Count(item => item.Kind == AgentEventKind.Bought);
        var before = Receipts(a);
        // The handoff: the request is already going out; its sent mark is still on the way.
        var going = new AgentSkillDraft.Dispatch();
        Assert.True(going.BeginSend());
        var captured = 0;
        void Capture() { if (Interlocked.Exchange(ref captured, 1) == 0) learnings.RecordCharge(a.Id, "t1", "music-bed", 0.03m); }
        Assert.NotNull(learnings.HoldCharge(going, Capture, () => { }));

        Project? saved = null;
        var leaving = new ProjectLeaveBoundary(editorA).BeginAsync(() => { saved = editorA.Project; return Task.CompletedTask; });
        Assert.Null(saved);
        Assert.Null(learnings.HoldCharge(new AgentSkillDraft.Dispatch(), () => { }, () => { }));
        going.MarkSent();
        await leaving;
        Assert.NotNull(saved);
        Assert.Equal(before + 1, Receipts(saved));
        Assert.Equal(EditorViewModel.ChatLeavingReason, learnings.WriteReason);

        // B opens; A's request comes back late, and a stray write names B.
        var editorB = new EditorViewModel(b);
        var leftA = editorA.Project;
        Capture();
        learnings.RecordCharge(a.Id, "t1", "music-bed", 0.03m);
        learnings.RecordCharge(b.Id, "t1", "music-bed", 0.03m);
        Assert.Same(leftA, editorA.Project);
        Assert.Same(b, editorB.Project);
        Assert.Null(learnings.HoldCharge(new AgentSkillDraft.Dispatch(), () => { }, () => { }));
        var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(saved));
        Assert.Equal(before + 1, Receipts(reopened));
    }

    private static RawCompletion Edit(JsonNode edit, string model) => new(null, edit.DeepClone().AsObject(), model, new StopKind.Complete(), null, null);

    [Fact]
    public async Task RewordingAfterThePriceNeedsANewPriceAndApproveSendsTheNewRule()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        var reworded = replay["reword"]!["rule"]!.GetValue<string>();
        using var fixture = Open(usesApiKey: true);
        var billed = new ScriptedConnector(new ScriptedConnector.Reply[] { (_, model, _) => Task.FromResult(Edit(replay["reword"]!["edit"]!, model)) },
            authMethod: "api_key");
        fixture.Model.Connector = _ => billed;
        fixture.Model.Register(fixture.Project.Id, new PricedChat());
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        Assert.Equal(fixture.Learning.Id, fixture.Model.Quote?.Id);

        fixture.Model.Reword(fixture.Learning.Id, reworded);
        // The creator presses the Approve the row now shows.
        if (fixture.Model.Quote?.Id == fixture.Learning.Id) await fixture.Model.ConfirmQuoteAsync(Cancellation);
        else
        {
            await fixture.Model.ApproveAsync(fixture.Model.Learnings.Single(), Cancellation);
            await fixture.Model.ConfirmQuoteAsync(Cancellation);
        }
        var sent = Assert.Single(billed.Requests);
        Assert.Contains(reworded, sent.Instruction);
        Assert.DoesNotContain(fixture.Learning.Rule, sent.Instruction);
        Assert.Equal((reworded, LearningState.Approved), (fixture.Model.Learnings.Single().Rule, fixture.Model.Learnings.Single().State));
    }

    /// <summary>N3: the price is for the recipe it quoted. If the skill changes before the creator confirms, nothing is sent.</summary>
    [Fact]
    public async Task ASkillChangedAfterThePriceSendsNothing()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open(usesApiKey: true);
        var billed = new ScriptedConnector(new ScriptedConnector.Reply[] { (_, model, _) => Task.FromResult(Edit(replay["approve"]!["edit"]!, model)) },
            authMethod: "api_key");
        fixture.Model.Connector = _ => billed;
        fixture.Model.Register(fixture.Project.Id, new PricedChat());
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        Assert.Equal(fixture.Learning.Id, fixture.Model.Quote?.Id);
        // The creator edits the skill in Settings → Skills while the price is shown.
        var skills = new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root);
        var recipe = skills.Library().Entries.Single(entry => entry.Name == "music-bed").Markdown;
        skills.Save(recipe + "Fade the bed out under the last line.\n", editing: "music-bed");
        await fixture.Model.ConfirmQuoteAsync(Cancellation);
        Assert.Empty(billed.Requests);
        Assert.Equal(LearningsStore.RecipeChanged, fixture.Model.RowErrors.GetValueOrDefault(fixture.Learning.Id));
        Assert.Equal(LearningState.Offered, fixture.Model.Learnings.Single().State);
    }

    /// <summary>VoxClip stopped after saving the skill but before marking the offer: the skill has the rule and the offer a pending mark.</summary>
    private static SkillEditorStore CutOffAfterTheSkillWasSaved(Fixture fixture)
    {
        var edit = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!["approve"]!["edit"]!.AsObject();
        var store = new LearningsStore(fixture.Root);
        var skills = new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root);
        var recipe = skills.Library().Entries.Single(entry => entry.Name == "music-bed").Markdown;
        var saved = SkillPassages.Apply(edit.DeepClone(), recipe);
        var request = store.Begin(fixture.Learning.Id, fixture.Learning.Rule, "music-bed", SkillPassages.Hash(recipe), skills).Request!;
        store.Record(fixture.Learning.Id, request, (JsonObject)edit.DeepClone());
        store.Update(fixture.Learning.Id, learning => learning with { Pending = new LearningPending("music-bed", SkillPassages.Hash(saved)) });
        skills.Save(saved, editing: "music-bed");
        return skills;
    }

    /// <summary>N7: Decline on the row loaded before the cut-off finds the approval, so the rule can't be declined while it's in the skill.</summary>
    [Fact]
    public void DeclineAfterTheSkillWasSavedFindsTheApproval()
    {
        using var fixture = Open();
        var skills = CutOffAfterTheSkillWasSaved(fixture);
        fixture.Model.Decline(fixture.Learning.Id);
        Assert.Equal(LearningState.Approved, fixture.Model.Learnings.Single().State);
        Assert.Equal("This rule is already in the skill.", fixture.Model.RowErrors.GetValueOrDefault(fixture.Learning.Id));
        Assert.Single(skills.History("music-bed"));
    }

    /// <summary>
    /// P5: a rule whose save may already be in its skill changes only after recovery. While recovery can't finish (here learnings.json
    /// can't be written), the row and its chat line are read-only with the reason, and Decline and Reword change nothing. Once the file
    /// is writable again, the next Reword runs recovery first and finds the approval.
    /// </summary>
    [Fact]
    public void ARuleWhoseSaveCantBeCheckedStaysReadOnly()
    {
        using var fixture = Open();
        var skills = CutOffAfterTheSkillWasSaved(fixture);
        var model = fixture.Model;
        var id = fixture.Learning.Id;
        FileStream? locked = null;
        if (OperatingSystem.IsWindows()) locked = new FileStream(model.Store.FilePath, FileMode.Open, FileAccess.Read, FileShare.Read);
        else File.SetUnixFileMode(fixture.Root, UnixFileMode.UserRead | UnixFileMode.UserExecute);
        try
        {
            model.Reload();
            var row = model.Learnings.Single();
            Assert.Equal(LearningState.Approving, row.State);
            Assert.NotNull(row.Pending);
            Assert.Equal(LearningsStore.Checking, model.ApproveReason(row));
            Assert.Equal(LearningsStore.Checking, model.CheckingReason(row));
            Assert.True(model.RowState(row).Checking);
            Assert.Equal(LearningsStore.Checking, fixture.Chat.Turns.Single(item => item.Turn.Id == "t1").Learning?.Checking);
            model.Decline(id);
            model.Reword(id, "Keep music low under my voice.");
            var unchanged = model.Learnings.Single();
            Assert.Equal((LearningState.Approving, fixture.Learning.Rule), (unchanged.State, unchanged.Rule));
            Assert.NotNull(unchanged.Pending);
        }
        finally
        {
            locked?.Dispose();
            if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(fixture.Root, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
        model.Reword(id, "Keep music low under my voice.");
        var settled = model.Learnings.Single();
        Assert.Equal((LearningState.Approved, fixture.Learning.Rule), (settled.State, settled.Rule));
        Assert.Equal("This rule is already in the skill.", model.RowErrors.GetValueOrDefault(id));
        Assert.Null(model.CheckingReason(settled));
        Assert.Single(skills.History("music-bed"));
    }

    /// <summary>N7: reopening Learnings finishes an approval cut off after the skill was saved.</summary>
    [Fact]
    public void ReopeningFinishesAnApprovalCutOffAfterTheSkillWasSaved()
    {
        using var fixture = Open();
        CutOffAfterTheSkillWasSaved(fixture);
        fixture.Model.Reload();
        Assert.Equal(LearningState.Approved, fixture.Model.Learnings.Single().State);
        Assert.Null(fixture.Model.Learnings.Single().Pending);
    }

    /// <summary>
    /// N1: a priced approval whose connector fails after the request went out is Interrupted, never resent on its own. Try again is a
    /// fresh priced click with a new request.
    /// </summary>
    [Fact]
    public async Task AFailureAfterDispatchIsInterruptedAndTryAgainIsAFreshPricedClick()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open(usesApiKey: true);
        var billed = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (request, _, _) =>
            {
                request.SkillDraftDispatch?.MarkSent();
                return Task.FromException<RawCompletion>(new HttpRequestException("The connection was lost."));
            },
            (request, model, _) =>
            {
                request.SkillDraftDispatch?.MarkSent();
                return Task.FromResult(Edit(replay["approve"]!["edit"]!, model));
            },
        }, authMethod: "api_key");
        fixture.Model.Connector = _ => billed;
        var priced = new PricedChat();
        fixture.Model.Register(fixture.Project.Id, priced);
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        await fixture.Model.ConfirmQuoteAsync(Cancellation);
        var interrupted = fixture.Model.Learnings.Single();
        Assert.True(interrupted.State == LearningState.Approving && interrupted.Request is not null);
        Assert.True(fixture.Model.IsInterrupted(interrupted));
        Assert.Equal(LearningsSettingsModel.InterruptedText, fixture.Model.RowState(interrupted).Status);
        Assert.Equal("Try again", fixture.Model.ApproveTitle(interrupted));

        await fixture.Model.ApproveAsync(interrupted, Cancellation);
        Assert.Single(billed.Requests);
        Assert.StartsWith("Try again · up to $", fixture.Model.ApproveTitle(interrupted));
        await fixture.Model.ConfirmQuoteAsync(Cancellation);
        Assert.Equal(2, billed.Requests.Count);
        Assert.Equal(LearningState.Approved, fixture.Model.Learnings.Single().State);
        // P2: each request is recorded once, when it is sent: the interrupted one and the fresh Try again.
        Assert.Equal(2, priced.Charges.Count);
    }

    /// <summary>
    /// P2: a paid learning request is recorded as a purchase on the turn that offered the rule when it is sent, so a reopened editor
    /// still counts an interrupted one against the video's cap. With earlier purchases leaving just this price, Try again is over the
    /// cap after reopening.
    /// </summary>
    [Fact]
    public async Task AnInterruptedChargeStillCountsAfterReopening()
    {
        using var fixture = Open(usesApiKey: true);
        var billed = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (request, _, _) =>
            {
                request.SkillDraftDispatch?.MarkSent();
                return Task.FromException<RawCompletion>(new HttpRequestException("The connection was lost."));
            },
        }, authMethod: "api_key");
        var project = fixture.Project;
        ILearningsChat chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var priced = new PricedChat(chat.RecordCharge);
        var model = fixture.Model;
        model.Connector = _ => billed;
        model.Register(fixture.Project.Id, priced);
        await model.ApproveAsync(fixture.Learning, Cancellation);
        var price = model.Quote!.Value.Prepared.MaximumUsd!.Value;
        priced.Cap = new MakeItBudget(price);
        await model.ConfirmQuoteAsync(Cancellation);
        var interrupted = model.Learnings.Single();
        Assert.True(model.IsInterrupted(interrupted));
        Assert.Equal(price, AgentOffers.Spent(project));
        Assert.Contains(project.AgentThread!.Turns.Single(turn => turn.Id == fixture.Learning.TurnId).Events, entry => entry.Kind == AgentEventKind.Bought);

        // Reopen the editor with earlier purchases that leave just this price.
        var earlier = AgentOffers.RecordCharge(project, project.AgentThread.Turns[0].Id, "Earlier purchase", new ClipsAutopilotSettings().CapUsd - price,
            DateTimeOffset.UtcNow);
        var reopened = new EditorViewModel(earlier);
        Assert.Equal(0m, reopened.VideoSpendBudget.Remaining);
        priced.Cap = reopened.VideoSpendBudget;
        await model.ApproveAsync(interrupted, Cancellation);
        Assert.Equal("This request would exceed the video's cap.", model.PriceReason(model.Learnings.Single()));
        Assert.Single(billed.Requests);
    }

    /// <summary>N1: reopening Learnings after VoxClip stopped before the reply shows the row as Interrupted.</summary>
    [Fact]
    public void AnApprovalCutOffBeforeItsReplyIsInterruptedAfterReopening()
    {
        using var fixture = Open();
        var skills = new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root);
        var recipe = skills.Library().Entries.Single(entry => entry.Name == "music-bed").Markdown;
        new LearningsStore(fixture.Root).Begin(fixture.Learning.Id, fixture.Learning.Rule, "music-bed", SkillPassages.Hash(recipe), skills);
        fixture.Model.Reload();
        var row = fixture.Model.Learnings.Single();
        Assert.True(fixture.Model.IsInterrupted(row));
        Assert.Equal("Try again", fixture.Model.ApproveTitle(row));
        Assert.Null(fixture.Model.ApproveReason(row));
    }

    /// <summary>N10: Approve saves the draft shown first. A draft that won't save stops Approve: the error stays and nothing is sent.</summary>
    [Fact]
    public async Task ADraftThatWontSaveStopsApprove()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open();
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[] { (_, model, _) => Task.FromResult(Edit(replay["approve"]!["edit"]!, model)) });
        fixture.Model.Connector = _ => connector;
        await fixture.Model.ApproveDraftAsync(fixture.Learning.Id, "Use Roboto. Never use Arial.", Cancellation);
        Assert.Empty(connector.Requests);
        Assert.Equal("Write the rule as one sentence on one line, in at most 200 characters.", fixture.Model.RowErrors.GetValueOrDefault(fixture.Learning.Id));
        Assert.Equal((LearningState.Offered, fixture.Learning.Rule), (fixture.Model.Learnings.Single().State, fixture.Model.Learnings.Single().Rule));
    }

    [Fact]
    public async Task DeclineWhileTheConnectorWaitsEndsDeclined()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open();
        var arrived = new TaskCompletionSource();
        var release = new TaskCompletionSource();
        var gated = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, _) =>
        {
            arrived.TrySetResult();
            await release.Task;
            return Edit(replay["approve"]!["edit"]!, model);
        });
        fixture.Model.Connector = _ => gated;
        var approving = fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        await arrived.Task.WaitAsync(Cancellation);
        fixture.Chat.DeclineLearning(fixture.Learning.Id);
        release.SetResult();
        await approving;
        Assert.Equal(LearningState.Declined, fixture.Model.Learnings.Single().State);
        Assert.Null(fixture.Model.Busy);
        Assert.Empty(new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root).History("music-bed"));
    }

    [Fact]
    public async Task AReplyLearningsCantStoreIsSavedOnRetryWithoutASecondRequest()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open();
        Directory.CreateDirectory(Path.Combine(fixture.Root, "skills"));
        FileStream? locked = null;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
        {
            // After dispatch, learnings.json can't be replaced; skills/ stays writable.
            if (OperatingSystem.IsWindows()) locked = new FileStream(fixture.Model.Store.FilePath, FileMode.Open, FileAccess.Read, FileShare.None);
            else File.SetUnixFileMode(fixture.Root, UnixFileMode.UserRead | UnixFileMode.UserExecute);
            return Task.FromResult(Edit(replay["approve"]!["edit"]!, model));
        });
        fixture.Model.Connector = _ => connector;
        void Unlock()
        {
            locked?.Dispose();
            if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(fixture.Root, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
        var skills = new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root);
        try
        {
            await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
            Assert.Equal(LearningsSettingsModel.ReplyHeld, fixture.Model.RowErrors[fixture.Learning.Id]);
            Assert.Empty(skills.History("music-bed"));
        }
        finally { Unlock(); }

        fixture.Model.Reload();
        var retry = fixture.Model.Learnings.Single();
        Assert.Equal(LearningState.Approving, retry.State);
        Assert.Null(fixture.Model.ApproveReason(retry));
        await fixture.Model.ApproveAsync(retry, Cancellation);
        Assert.Single(connector.Requests);
        Assert.Equal(LearningState.Approved, fixture.Model.Learnings.Single().State);
        Assert.False(fixture.Model.RowErrors.ContainsKey(fixture.Learning.Id));
        Assert.Single(skills.History("music-bed"));
    }

    /// <summary>P4: a draft that won't save leaves the reply already paid for. Restoring the wording saves that reply with no new request.</summary>
    [Fact]
    public async Task ADraftThatWontSaveKeepsTheHeldReply()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open();
        Directory.CreateDirectory(Path.Combine(fixture.Root, "skills"));
        FileStream? locked = null;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
        {
            // After dispatch, learnings.json can't be replaced; skills/ stays writable.
            if (OperatingSystem.IsWindows()) locked = new FileStream(fixture.Model.Store.FilePath, FileMode.Open, FileAccess.Read, FileShare.Read);
            else File.SetUnixFileMode(fixture.Root, UnixFileMode.UserRead | UnixFileMode.UserExecute);
            return Task.FromResult(Edit(replay["approve"]!["edit"]!, model));
        });
        var model = fixture.Model;
        model.Connector = _ => connector;
        var id = fixture.Learning.Id;
        var skills = new SkillEditorStore(FixtureLoader.SharedRoot, fixture.Root);
        try
        {
            await model.ApproveAsync(fixture.Learning, Cancellation);
            Assert.Equal(LearningsSettingsModel.ReplyHeld, model.RowErrors[id]);
            await model.ApproveDraftAsync(id, "Use Roboto. Never use Arial.", Cancellation);
            Assert.Equal("Write the rule as one sentence on one line, in at most 200 characters.", model.RowErrors[id]);
            var kept = model.Learnings.Single();
            Assert.Equal((LearningState.Approving, fixture.Learning.Rule, false), (kept.State, kept.Rule, model.IsInterrupted(kept)));
        }
        finally
        {
            locked?.Dispose();
            if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(fixture.Root, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
        await model.ApproveDraftAsync(id, fixture.Learning.Rule, Cancellation);
        Assert.Single(connector.Requests);
        Assert.Equal(LearningState.Approved, model.Learnings.Single().State);
        Assert.False(model.RowErrors.ContainsKey(id));
        Assert.Single(skills.History("music-bed"));
    }

    [Fact]
    public void ApproveWithAnApiKeyNeedsTheProjectAndKeyApproval()
    {
        using var fixture = Open(usesApiKey: true);
        Assert.Equal(AgentSkillDraft.KeyApprovalReason, fixture.Model.ApproveReason(fixture.Learning));
        fixture.Chat.DetachLearnings();
        Assert.Equal(LearningsSettingsModel.OpenProjectReason, fixture.Model.ApproveReason(fixture.Learning));
    }

    /// <summary>LL7: Allow and the first Approve wait on the same write reason as the priced confirmation.</summary>
    [Fact]
    public async Task AllowAndTheFirstApproveWaitWhileTheProjectCantBeWritten()
    {
        using var fixture = Open(usesApiKey: true);
        var editor = new EditorViewModel(fixture.Project);
        editor.SetMediaUnavailable(true);
        fixture.Chat.WorkspaceEditor = editor;
        editor.Chat = fixture.Chat;
        Assert.Equal(EditorViewModel.ChatRecordingMissingReason, fixture.Chat.WriteReason);
        Assert.Equal(EditorViewModel.ChatRecordingMissingReason, fixture.Model.ApproveReason(fixture.Learning));

        var keyed = new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>(), ConnectorId.ClaudeCode, authMethod: "api_key");
        fixture.Model.Connector = _ => keyed;
        var budget = new MakeItBudget(5m);
        fixture.Chat.DetachLearnings();
        var chat = new AgentChatViewModel(() => fixture.Project, (_, _) => false, cap: () => budget)
        {
            Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true),
            WorkspaceEditor = editor,
        };
        editor.Chat = chat;
        chat.AttachLearnings(fixture.Model);
        var binding = new AgentChatBinding(ConnectorId.ClaudeCode, "fixture");
        chat.CurrentBinding = () => (binding, "Claude Code");
        chat.AttachSession(chat.NewSession(fixture.Project, FixtureLoader.SharedRoot, () => new AgentChatProvision.Bound(binding, keyed)));
        LearningRowState Row() => fixture.Model.RowState(fixture.Model.Learnings.Single());
        Assert.NotNull(Row().Allow);
        Assert.Equal(EditorViewModel.ChatRecordingMissingReason, Row().AllowReason);
        await fixture.Model.AllowAsync(fixture.Learning.Id, Assert.IsType<AgentChatViewModel.PricedOffer>(Row().Offer), Cancellation);
        Assert.NotNull(Row().Allow);
        Assert.False(chat.KeyApproved(binding));
    }

    /// <summary>Decision 1 (#112): a priced rule from a turn on another model than the one this thread allowed. Its own line
    /// offers Allow for that model; Approve then shows the price, and the edit goes to that model once.</summary>
    [Fact]
    public async Task APricedLearningFromAnotherModelsTurnAllowsThatModelOnItsLineThenPricesAndSendsOnce()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/learnings.json"))!;
        using var fixture = Open(usesApiKey: true);
        var models = new List<string>();
        var keyed = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => { lock (models) models.Add(model); return Task.FromResult(Edit(replay["approve"]!["edit"]!, model)); },
        }, ConnectorId.ClaudeCode, authMethod: "api_key");
        fixture.Model.Connector = _ => keyed;
        // The project's chat, with a cap: this thread allowed Claude Code on model-y; the rule came from a turn on "fixture".
        var budget = new MakeItBudget(5m);
        var chat = new AgentChatViewModel(() => fixture.Project, (_, _) => false, cap: () => budget)
        {
            Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true),
        };
        fixture.Chat.DetachLearnings();
        chat.AttachLearnings(fixture.Model);
        try
        {
            var allowedY = new AgentChatBinding(ConnectorId.ClaudeCode, "model-y");
            chat.CurrentBinding = () => (allowedY, "Claude Code");
            chat.AttachSession(chat.NewSession(fixture.Project, FixtureLoader.SharedRoot, () => new AgentChatProvision.Bound(allowedY, keyed)));
            chat.Session!.Allow(allowedY);
            Assert.True(chat.KeyApproved(chat.RequestBinding("claude-code", "model-y")));
            Learning Current() => fixture.Model.Learnings.Single();
            LearningRowState Row() => fixture.Model.RowState(Current());

            Assert.Equal("Claude Code · fixture", Row().Allow);
            Assert.Contains("allow", LearningsSettingsModel.ButtonKeys(Row()));
            Assert.Equal(AgentSkillDraft.KeyApprovalReason, fixture.Model.ApproveReason(Current()));
            await fixture.Model.ApproveAsync(Current(), Cancellation);
            Assert.Null(fixture.Model.Quote);
            Assert.Empty(models);

            // Declined, the rule can't be approved from here, so its line offers no Allow; Undo brings it back (#112).
            fixture.Model.Decline(fixture.Learning.Id);
            Assert.Equal(LearningState.Declined, Current().State);
            Assert.Null(Row().Allow);
            fixture.Model.UndoDecline(fixture.Learning.Id);
            Assert.Equal("Claude Code · fixture", Row().Allow);

            await fixture.Model.AllowAsync(fixture.Learning.Id, Assert.IsType<AgentChatViewModel.PricedOffer>(Row().Offer), Cancellation);
            Assert.Null(Row().Allow);
            Assert.Null(fixture.Model.ApproveReason(Current()));
            await fixture.Model.ApproveAsync(Current(), Cancellation);
            Assert.NotNull(Row().Price);
            Assert.Null(fixture.Model.PriceReason(Current()));
            Assert.Empty(models);
            await fixture.Model.ConfirmQuoteAsync(Cancellation);
            Assert.Equal(["fixture"], models);
            Assert.Equal(LearningState.Approved, Current().State);
        }
        finally { chat.DetachLearnings(); }
    }

    /// <summary>N5 (#112): the select-agent path with Learnings already open. When the probe of the chat's agent finishes,
    /// the open line looks again: Allow shows without switching panes.</summary>
    [Fact]
    public void AProbeOfTheChatsAgentUpdatesTheOpenLearningsLine()
    {
        using var fixture = Open(usesApiKey: null);
        var changes = 0;
        fixture.Model.Changed += () => changes++;
        LearningRowState Row() => fixture.Model.RowState(fixture.Model.Learnings.Single());
        Assert.Null(Row().Allow);
        Assert.StartsWith("Select ", Row().Reason);

        fixture.Chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true);
        fixture.Chat.ProbeCompleted();
        Assert.True(changes > 0, "the open pane hears the probe");
        Assert.Equal("Claude Code · fixture", Row().Allow);
    }

    /// <summary>M4 (#112): a CLI rule's line Allow and its Approve read the open chat's one answer about the binding, so
    /// Allow leads to the price; nothing else is asked how the CLI is signed in.</summary>
    [Fact]
    public async Task ACliLearningsAllowLeadsToItsPrice()
    {
        using var fixture = Open(usesApiKey: true);
        var keyed = new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>(), ConnectorId.ClaudeCode, authMethod: "api_key");
        fixture.Model.Connector = _ => keyed;
        var budget = new MakeItBudget(5m);
        var chat = new AgentChatViewModel(() => fixture.Project, (_, _) => false, cap: () => budget)
        {
            Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true),
        };
        fixture.Chat.DetachLearnings();
        chat.AttachLearnings(fixture.Model);
        try
        {
            var binding = new AgentChatBinding(ConnectorId.ClaudeCode, "fixture");
            chat.CurrentBinding = () => (binding, "Claude Code");
            chat.AttachSession(chat.NewSession(fixture.Project, FixtureLoader.SharedRoot, () => new AgentChatProvision.Bound(binding, keyed)));
            chat.ProbeCompleted();
            Learning Current() => fixture.Model.Learnings.Single();
            LearningRowState Row() => fixture.Model.RowState(Current());

            Assert.Equal(AgentSkillDraft.KeyApprovalReason, fixture.Model.ApproveReason(Current()));
            await fixture.Model.AllowAsync(fixture.Learning.Id, Assert.IsType<AgentChatViewModel.PricedOffer>(Row().Offer), Cancellation);
            Assert.Null(Row().Allow);
            Assert.Null(fixture.Model.ApproveReason(Current()));
            await fixture.Model.ApproveAsync(Current(), Cancellation);
            Assert.NotNull(Row().Price);
            Assert.Empty(keyed.Requests);
        }
        finally { chat.DetachLearnings(); }
    }

    /// <summary>M6 (#112): the line's state carries the offer its Allow shows, so a mode change with an equal label still
    /// rebuilds the line, and the button grants only the offer it rendered.</summary>
    [Fact]
    public async Task ALearningsAllowGrantsTheOfferItsLineShowed()
    {
        using var fixture = Open(usesApiKey: true);
        var keyed = new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>(), ConnectorId.ClaudeCode, authMethod: "api_key");
        var project = fixture.Project;
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true),
        };
        fixture.Chat.DetachLearnings();
        chat.AttachLearnings(fixture.Model);
        try
        {
            chat.CurrentBinding = () => (new AgentChatBinding(ConnectorId.ClaudeCode, "fixture", DefaultMode: chat.Mode), "Claude Code");
            chat.AttachSession(chat.NewSession(project, FixtureLoader.SharedRoot,
                () => new AgentChatProvision.Bound(new AgentChatBinding(ConnectorId.ClaudeCode, "fixture", DefaultMode: chat.Mode), keyed)));
            LearningRowState Row() => fixture.Model.RowState(fixture.Model.Learnings.Single());
            var shown = Row();
            var offer = Assert.IsType<AgentChatViewModel.PricedOffer>(shown.Offer);

            // The idle chat changes mode and the pane refreshes: the label is the same, the binding isn't, so the line's state
            // differs and its Allow is rebuilt. The old button grants nothing; the rebuilt one grants what it shows.
            Assert.True(chat.SetMode(chat.Mode == AgentMode.Claude ? AgentMode.Propose : AgentMode.Claude));
            var refreshed = Row();
            var now = Assert.IsType<AgentChatViewModel.PricedOffer>(refreshed.Offer);
            Assert.Equal(shown.Allow, refreshed.Allow);
            Assert.NotEqual(shown, refreshed);
            Assert.NotEqual(offer.Binding.Key, now.Binding.Key);
            await fixture.Model.AllowAsync(fixture.Learning.Id, offer, Cancellation);
            Assert.False(chat.KeyApproved(offer.Binding) || chat.KeyApproved(now.Binding));
            await fixture.Model.AllowAsync(fixture.Learning.Id, now, Cancellation);
            Assert.True(chat.KeyApproved(now.Binding));
            Assert.Null(Row().Allow);
        }
        finally { chat.DetachLearnings(); }
    }

    /// <summary>Decision 1 (#112): with the rule's project closed, Approve says to open it and keeps no quote.</summary>
    [Fact]
    public async Task APricedLearningWhoseProjectIsClosedSaysToOpenItAndStoresNoQuote()
    {
        using var fixture = Open(usesApiKey: true);
        fixture.Chat.DetachLearnings();
        Assert.Equal("Open the project this rule came from to draft this skill.", fixture.Model.ApproveReason(fixture.Learning));
        Assert.Null(fixture.Model.RowState(fixture.Learning).Allow);
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        Assert.Null(fixture.Model.Quote);
        Assert.Null(fixture.Model.RowState(fixture.Model.Learnings.Single()).Price);
    }

    /// <summary>Decision 1 (#112): a rule or a draft on a connector the app no longer offers says so, naming it, and sends
    /// nothing.</summary>
    [Fact]
    public async Task ADraftOrLearningOnAConnectorNoLongerOfferedSaysItIsUnavailable()
    {
        using var fixture = Open(usesApiKey: true);
        fixture.Chat.Provider = new(ConnectorId.Codex, "Codex", "billed to your key", UsesApiKey: true);
        fixture.Chat.Agents = [fixture.Chat.Provider];
        fixture.Chat.PrepareSkill = (_, _) => throw new InvalidOperationException("No draft should start.");
        fixture.Chat.OpenSkill = (_, _) => { };
        fixture.Chat.Refresh();
        Assert.Equal("claude-code · fixture isn’t available now.", fixture.Model.ApproveReason(fixture.Learning));
        Assert.Null(fixture.Model.RowState(fixture.Learning).Allow);
        await fixture.Model.ApproveAsync(fixture.Learning, Cancellation);
        Assert.Null(fixture.Model.Quote);
        var turn = fixture.Chat.Turns.First(row => AgentSkillDraft.CanDraft(row.Turn) && row.Turn.Connector == "claude-code");
        Assert.Equal($"claude-code · {turn.Turn.Model} isn’t available now.", turn.SkillDraft?.Reason);
        Assert.Null(turn.SkillDraft?.Allow);
        await fixture.Chat.PrepareSkillAsync(turn.Turn, Cancellation);
    }

    [Fact]
    public void BothPlatformsNameTheLineAndItsActions()
    {
        var repo = Path.Combine(FixtureLoader.SharedRoot, "..");
        var windowsLine = File.ReadAllText(Path.Combine(repo, "apps/windows/src/VoxClip.WinUI/Controls/AgentChatView.xaml.cs"));
        var windowsPane = File.ReadAllText(Path.Combine(repo, "apps/windows/src/VoxClip.WinUI/Controls/LearningsSettingsPane.cs"));
        var mac = File.ReadAllText(Path.Combine(repo, "apps/macos/Sources/VoxClip/Learnings.swift"));
        foreach (var source in new[] { windowsLine, mac })
        {
            Assert.Contains("Review the rule for", source);
            Assert.Contains("Decline the rule for", source);
            Assert.Contains("Undo decline for", source);
        }
        Assert.Contains("line.AccessibleName", windowsLine);
        Assert.Contains("LearningsModel.lineLabel(learning)", mac);
        foreach (var source in new[] { windowsPane, mac })
        {
            Assert.Contains("\"Approve\"", source);
            Assert.Contains("\"Decline\"", source);
            Assert.Contains("\"Not now\"", source);
        }
        var settings = File.ReadAllText(Path.Combine(repo, "apps/windows/src/VoxClip.WinUI/SettingsWindow.xaml"));
        Assert.Contains("Tag=\"Learnings\"", settings);
    }
}
#endif
