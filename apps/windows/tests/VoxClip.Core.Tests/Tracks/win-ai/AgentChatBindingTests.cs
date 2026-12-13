#pragma warning disable CS1591
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>The connector is pinned for a busy period (#112): the session reads the app's provider only at the idle → busy
/// edge, and keeps its binding until it is idle again. The Mac runs the same cases.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatBindingTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    private static JsonObject Done() => new() { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true };

    /// <summary>The app's provider: the test changes what it says, as a Settings change would.</summary>
    private sealed class Choice(AgentChatProvision current)
    {
        public AgentChatProvision Current { get; set; } = current;
    }

    private static (AgentChatSession Session, string Clip1, string Clip2) Make(Choice choice)
    {
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>()));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, () => choice.Current);
        return (session, clips["clip1"]!.GetValue<string>(), clips["clip2"]!.GetValue<string>());
    }

    private static AgentChatProvision Bound(ScriptedConnector connector, string model) => new AgentChatProvision.Bound(new(connector.Id, model), connector);

    private static string Key(ScriptedConnector connector, string model) => new AgentChatBinding(connector.Id, model).Key;

    private static AgentRequest Ask(string text, string clip) => new(text, [], AgentAim.Clip(clip));

    private static string Message(string instruction)
    {
        const string marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n";
        var start = instruction.IndexOf(marker, StringComparison.Ordinal);
        if (start < 0) return instruction;
        start += marker.Length;
        var end = instruction.IndexOf('\n', start);
        return end < 0 ? instruction[start..] : instruction[start..end];
    }

    private static RawCompletion Completion(JsonObject reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);

    private static async Task Until(Func<bool> condition)
    {
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (!condition() && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.True(condition(), "The session never reached the state the test waits for.");
    }

    [Fact]
    public async Task APromotedFollowerKeepsThePinAndASendDuringItStaysOnA()
    {
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var follower = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var message = Message(request.Instruction);
            if (message.Contains("Tighten clip one", StringComparison.Ordinal)) await first.Task.WaitAsync(ct);
            if (message.Contains("Then trim clip one", StringComparison.Ordinal)) await follower.Task.WaitAsync(ct);
            return Completion(Done(), model);
        });
        var b = new ScriptedConnector([Done(), Done(), Done()], ConnectorId.Codex);
        var choice = new Choice(Bound(a, "model-a"));
        var (session, clip1, clip2) = Make(choice);
        var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await Until(() => a.Requests.Count == 1);
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));

        // Settings changes, then the first request ends and its follower is promoted (#112): the busy period never ends.
        choice.Current = Bound(b, "model-b");
        first.SetResult();
        await Until(() => a.Requests.Count == 2);
        Assert.True(session.IsBusy);
        Assert.Equal("model-a", session.Binding?.Model);
        Assert.Null(await session.SendAsync(Ask("Tighten clip two", clip2), Cancellation));
        Assert.Equal("model-a", session.Binding?.Model);
        follower.SetResult();
        await running.WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.Equal(3, a.Requests.Count);
        Assert.Empty(b.Requests);
    }

    [Fact]
    public async Task AllowAfterAStopReleasesOnlyTheApprovalAndRunOnRunsTheQueue()
    {
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var second = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var reading = new JsonObject { ["say"] = "Reading the clip.", ["calls"] = new JsonArray(), ["done"] = false };
        var a = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var index = Interlocked.Increment(ref calls);
            var message = Message(request.Instruction);
            if (index == 1 && message.Contains("Tighten clip one", StringComparison.Ordinal))
            {
                await first.Task.WaitAsync(ct);
                return Completion(reading, model);
            }
            if (message.Contains("Tighten clip two", StringComparison.Ordinal)) await second.Task.WaitAsync(ct);
            return Completion(Done(), model);
        });
        var (session, clip1, clip2) = Make(new Choice(Bound(a, "model-a")));
        var one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await Until(() => a.Requests.Count == 1);
        var two = session.SendAsync(Ask("Tighten clip two", clip2), Cancellation);
        await Until(() => a.Requests.Count == 2);
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));

        // Clip one's next check finds a key: it stops for approval while clip two still runs.
        a.AuthMethod = "api_key";
        first.SetResult();
        await Until(() => session.ApprovalBanner is not null);
        var approval = session.ApprovalBanner!;
        // Stop holds the follower, stops clip two, and makes the turn stopped for approval an ordinary stopped row (#112,
        // G9). Allow then releases only the approval: what Stop held waits for Run on, and Continue still resumes clip one.
        session.Stop();
        second.SetResult();
        await Until(() => session.Project.AgentThread?.Turns.FirstOrDefault(turn => turn.Request.Text == "Tighten clip two")?.State == AgentTurnState.Stopped);
        Assert.Null(await session.RespondAsync(approval, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation));
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await Task.WhenAll(one, two).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.Equal(2, a.Requests.Count);
        Assert.Null(session.ApprovalBanner);
        Assert.True(session.NeedsResume);
        Assert.Null(session.ResumeQueued());
        await Until(() => a.Requests.Count == 3);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await session.ResumeAsync(ct: Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await Until(() => a.Requests.Count == 4);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.False(session.IsBusy);
        Assert.Null(session.ApprovalBanner);
        Assert.False(session.NeedsResume);
        Assert.Equal(AgentTurnState.Kept, session.Project.AgentThread!.Turns.First(turn => turn.Request.Text == "Tighten clip one").State);
        Assert.Equal(AgentTurnState.Kept, session.Project.AgentThread!.Turns.First(turn => turn.Request.Text == "Then trim clip one").State);
    }

    [Fact]
    public async Task APreflightThatThrowsSettlesAndLeavesTheChatIdle()
    {
        var a = new ScriptedConnector([Done()])
        {
            StatusProbe = (_, _) => throw new InvalidOperationException("The model list had a number where a name belongs."),
        };
        var (session, clip1, _) = Make(new Choice(Bound(a, "model-a")));
        var sent = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        // An unexpected check failure ends like any failed check (#112): nothing is left checking, so the picker is free.
        await Until(() => !session.IsBusy);
        await sent.WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.Null(session.Binding);
        Assert.Empty(a.Requests);
        Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(session.Status);
    }

    [Fact]
    public async Task AResumeWhoseNewStampWouldNotFitIsRefusedAndKeepsItsCheckpoint()
    {
        var reading = new JsonObject { ["say"] = "Reading the clip.", ["calls"] = new JsonArray(), ["done"] = false };
        var a = new ScriptedConnector([reading]);
        var b = new ScriptedConnector([Done()], ConnectorId.Codex);
        var choice = new Choice(Bound(a, "model-a"));
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>()));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, () => choice.Current, stepBudget: 1);
        await session.SendAsync(Ask("Tighten clip one", clips["clip1"]!.GetValue<string>()), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        var thread = session.Project.AgentThread!;
        var turns = thread.Turns.ToArray();
        var index = Array.FindIndex(turns, turn => turn.Request.Text == "Tighten clip one");
        Assert.True(index >= 0);
        // The thread fills to a few bytes under its limit: the row fits as it is, a longer model name on it doesn't.
        turns[index] = turns[index] with { Steps = [new AgentStep("read_clip", true, "Read clip one", 5)] };
        var padding = new string('a', AgentThreadWire.MaxBytes - 8 - AgentThreadWire.Size(thread with { Turns = turns }));
        turns[index] = turns[index] with { Steps = [new AgentStep("read_clip", true, "Read clip one" + padding, 5)] };
        thread = thread with { Turns = turns };
        Assert.Equal(AgentThreadWire.MaxBytes - 8, AgentThreadWire.Size(thread));
        session.UpdateProject(session.Project with { AgentThread = thread });
        var saved = turns[index];

        // The resume runs on a new agent whose stamp can't fit (#112): it's refused before anything is sent and handed back,
        // and the row keeps its last valid checkpoint.
        choice.Current = Bound(b, "model-b" + new string('x', 32));
        await session.ResumeAsync(ct: Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.Empty(b.Requests);
        Assert.Equal(saved, session.Project.AgentThread!.Turns.First(turn => turn.Id == saved.Id));
        Assert.Equal([AgentChatSession.ChatFullReason], session.TakeRefusedRequests().Select(item => item.Reason));
        Assert.False(session.IsBusy);
    }

    [Fact]
    public async Task MakingASessionNeverReadsTheProvider()
    {
        var reads = 0;
        var a = new ScriptedConnector([Done()]);
        var choice = new Choice(Bound(a, "model-a"));
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>()));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, () => { Interlocked.Increment(ref reads); return choice.Current; });
        // The chat opening reads nothing (#112): the first send's idle → busy edge is the one read.
        Assert.Equal(0, reads);
        Assert.Null(await session.SendAsync(Ask("Tighten clip one", clips["clip1"]!.GetValue<string>()), Cancellation));
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(1, reads);
        Assert.Single(a.Requests);
    }

    [Fact]
    public async Task EveryStartInABusyPeriodRunsOnTheBindingItBeganWith()
    {
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([
            async (_, model, _) => { await gate.Task; return new RawCompletion(null, Done(), model, new StopKind.Complete(), null, null); },
            (_, model, _) => Task.FromResult(new RawCompletion(null, Done(), model, new StopKind.Complete(), null, null)),
            (_, model, _) => Task.FromResult(new RawCompletion(null, Done(), model, new StopKind.Complete(), null, null)),
        ]);
        var b = new ScriptedConnector([Done()], ConnectorId.Codex);
        var choice = new Choice(Bound(a, "model-a"));
        var (session, clip1, clip2) = Make(choice);
        var first = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (a.Requests.Count == 0 && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.True(session.IsBusy);
        Assert.Equal("model-a", session.Binding?.Model);

        // The provider changes mid-busy: a follower on the same clip and a request on another clip stay on A.
        choice.Current = Bound(b, "model-b");
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));
        Assert.Null(await session.SendAsync(Ask("Tighten clip two", clip2), Cancellation));
        Assert.Equal("model-a", session.Binding?.Model);
        gate.SetResult();
        await first;
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(3, a.Requests.Count);
        Assert.Empty(b.Requests);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);

        // The first request after idle reads the provider again.
        Assert.Null(await session.SendAsync(Ask("Tighten clip two again", clip2), Cancellation));
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Single(b.Requests);
        Assert.Equal(3, a.Requests.Count);
    }

    [Fact]
    public async Task AnIdleStartTheProviderRefusesReturnsItsReasonAndKeepsNothing()
    {
        var choice = new Choice(new AgentChatProvision.Refused("Choose an agent in Settings."));
        var (session, clip1, _) = Make(choice);
        Assert.Equal("Choose an agent in Settings.", await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation));
        Assert.Empty(session.QueuedRequests);
        Assert.False(session.IsBusy);
        Assert.Empty(session.Project.AgentThread?.Turns ?? []);
    }

    [Fact]
    public async Task KeyApprovalBelongsToTheBindingNotTheThread()
    {
        var a = new ScriptedConnector([Done()], authMethod: "api_key");
        var b = new ScriptedConnector([Done()], ConnectorId.Codex, "api_key");
        var choice = new Choice(Bound(a, "model-a"));
        var (session, clip1, clip2) = Make(choice);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        var approval = Assert.IsType<AgentChatApproval>(session.ApprovalBanner);
        Assert.Null(await session.RespondAsync(approval, true, Cancellation));
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Single(a.Requests);

        // Idle, the agent changes. B was never allowed: its banner shows and nothing reaches it.
        choice.Current = Bound(b, "model-b");
        await session.SendAsync(Ask("Tighten clip two", clip2), Cancellation);
        Assert.NotNull(session.ApprovalBanner);
        Assert.Empty(b.Requests);
    }

    [Fact]
    public async Task NotNowThenAnotherAgentRunsTheQueueOnlyAfterItsOwnCheck()
    {
        var a = new ScriptedConnector([Done()], authMethod: "api_key");
        var b = new ScriptedConnector([Done()], ConnectorId.Codex, "api_key");
        var choice = new Choice(Bound(a, "model-a"));
        var (session, clip1, _) = Make(choice);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        var approval = Assert.IsType<AgentChatApproval>(session.ApprovalBanner);
        await session.RespondAsync(approval, false, Cancellation);
        // Not now ends the hold: the request stays saved for Run on, nothing is busy and nothing is pinned.
        Assert.Null(session.ApprovalBanner);
        Assert.Null(session.NeededApproval);
        Assert.True(session.NeedsResume);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);

        choice.Current = Bound(b, "model-b");
        // Run on carries the binding its header named: the old one is refused, and B's own check asks again.
        Assert.Equal(AgentChatSession.AgentChangedReason, session.ResumeQueued(Key(a, "model-a")));
        Assert.True(session.NeedsResume);
        Assert.Null(session.ResumeQueued(Key(b, "model-b")));
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.NotNull(session.ApprovalBanner);
        Assert.Empty(a.Requests);
        Assert.Empty(b.Requests);
    }

    [Fact]
    public async Task AnAllowForAnAgentThatChangedIsRefusedAndTheQueueWaitsForTheNewOne()
    {
        var a = new ScriptedConnector([Done()], authMethod: "api_key");
        var b = new ScriptedConnector([Done()], ConnectorId.Codex);
        var choice = new Choice(Bound(a, "model-a"));
        var (session, clip1, _) = Make(choice);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        var approval = Assert.IsType<AgentChatApproval>(session.ApprovalBanner);

        choice.Current = Bound(b, "model-b");
        Assert.Equal(AgentChatSession.AgentChangedReason, await session.RespondAsync(approval, true, Cancellation));
        Assert.Null(session.ApprovalBanner);
        Assert.True(session.NeedsResume);
        Assert.Null(session.ResumeQueued(Key(b, "model-b")));
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Empty(a.Requests);
        Assert.Single(b.Requests);
    }

    [Fact]
    public async Task AnAnswerInABusyPeriodGoesToTheAgentThatAsked()
    {
        var asking = new JsonObject
        {
            ["say"] = "Which tone?", ["calls"] = new JsonArray(), ["done"] = false,
            ["question"] = new JsonObject { ["text"] = "Pick a tone", ["answers"] = new JsonArray("Crisp", "Warm") },
        };
        var a = new ScriptedConnector([asking, Done()]);
        var b = new ScriptedConnector([Done()], ConnectorId.Codex);
        var choice = new Choice(Bound(a, "model-a"));
        var (session, clip1, _) = Make(choice);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        var question = Assert.Single(session.OpenQuestions);
        Assert.True(session.IsBusy);
        Assert.Equal("model-a", session.Binding?.Model);

        // The provider changes while the question is open: the answer still goes to the agent that asked.
        choice.Current = Bound(b, "model-b");
        Assert.Null(await session.AnswerAsync(question.TurnId, Ask("Crisp", clip1), Cancellation));
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(2, a.Requests.Count);
        Assert.Empty(b.Requests);
        // An answer to a question that closed is refused at once, and nothing is sent.
        Assert.Equal(AgentChatSession.QuestionClosedReason, await session.AnswerAsync(question.TurnId, Ask("Warm", clip1), Cancellation));
        Assert.Equal(2, a.Requests.Count);
    }

    [Fact]
    public async Task AResumeOnAnotherAgentRunsThereAndSaysSoOnItsRow()
    {
        var a = new ScriptedConnector([(_, _, _) => throw new InvalidOperationException("Offline")]);
        var b = new ScriptedConnector([Done()], ConnectorId.Codex);
        var choice = new Choice(Bound(a, "model-a"));
        var (session, clip1, _) = Make(choice);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        Assert.Equal("claude-code", session.Project.AgentThread!.Turns[0].Connector);

        // Idle, the agent changes, and the creator resumes: the turn runs on B and its row names B before it goes out.
        choice.Current = Bound(b, "model-b");
        await session.ResumeAsync(ct: Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Single(b.Requests);
        var row = session.Project.AgentThread!.Turns[0];
        Assert.Equal("codex", row.Connector);
        Assert.Equal("model-b", row.Model);
        Assert.Equal(AgentTurnState.Kept, row.State);
    }

    /// <summary>The editor's review level and live context, as the app's readers give them now.</summary>
    private sealed class Live
    {
        public AgentReviewLevel Level { get; set; } = AgentReviewLevel.Balanced;
        public decimal Cap { get; set; } = 1m;
    }

    [Fact]
    public async Task RunOnAfterReopenReadsTheLiveReviewLevelAndContext()
    {
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var clip1 = clips["clip1"]!.GetValue<string>();
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>()));
        // A request saved in the queue, as after reopening the project.
        var saved = new AgentTurn("saved", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(0), new("Tighten clip one", [], AgentAim.Clip(clip1)),
            "claude-code", "model-a", "", [], AgentTurnState.Queued, [], [], []);
        project = project with { AgentThread = new AgentThread("reopened", AgentMode.Propose, [saved]) };
        var a = new ScriptedConnector([Done()]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, () => Bound(a, "model-a"));
        var live = new Live();
        session.ReadReviewLevel = () => live.Level;
        session.ReadLiveContext = () => new(ClipId: clip1, CapLeft: live.Cap);
        // The creator changes both after the session was made: Run on reads them as they are then.
        live.Level = AgentReviewLevel.More;
        live.Cap = 7.31m;
        Assert.True(session.NeedsResume);
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation);
        var sent = Assert.Single(a.Requests);
        Assert.Contains("Check with me — More:", sent.System + sent.Instruction);
        Assert.Contains("7.31", sent.Instruction);
    }
}
