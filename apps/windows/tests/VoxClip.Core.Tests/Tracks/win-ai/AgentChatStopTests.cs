#pragma warning disable CS1591
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>One Stop reaches idle, and nothing goes out after it (#112). The Mac runs the same cases.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatStopTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;
    private static readonly TimeSpan Bound = TimeSpan.FromSeconds(10);

    private static JsonObject Done() => new() { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true };
    private static JsonObject Reading() => new() { ["say"] = "Reading the clip.", ["calls"] = new JsonArray(), ["done"] = false };
    private static JsonObject Asking() => new()
    {
        ["say"] = "Which tone?", ["calls"] = new JsonArray(), ["done"] = false,
        ["question"] = new JsonObject { ["text"] = "Pick a tone", ["answers"] = new JsonArray("Crisp", "Warm") },
    };

    private static RawCompletion Completion(JsonNode reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);

    private static (Project Project, string Clip1) Clips()
    {
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        return (ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>())), clips["clip1"]!.GetValue<string>());
    }

    private static AgentRequest Ask(string text, string clip) => new(text, [], AgentAim.Clip(clip));

    private static async Task WaitForRequestAsync(ScriptedConnector connector)
    {
        var deadline = DateTime.UtcNow + Bound;
        while (connector.Requests.Count == 0 && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.NotEmpty(connector.Requests);
    }

    /// <summary>Waits until <paramref name="connector"/> has received <paramref name="count"/> requests. The session's idle
    /// wait can return between a promoted request leaving its check and joining the running work (#145), so a test that
    /// counts requests after it waits for the count instead.</summary>
    private static async Task WaitForRequestsAsync(ScriptedConnector connector, int count)
    {
        var deadline = DateTime.UtcNow + Bound;
        while (connector.Requests.Count < count && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.Equal(count, connector.Requests.Count);
    }

    [Fact]
    public async Task OneStopReachesIdleAndHoldsTheQueuedFollower()
    {
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([
            async (_, model, _) => { await gate.Task; return Completion(Done(), model); },
            (_, model, _) => Task.FromResult(Completion(Done(), model)),
        ]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var first = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await WaitForRequestAsync(a);
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));
        Assert.Equal(["Then trim clip one"], session.QueuedRequests.Select(item => item.Request.Text));

        // One press: the running request stops, and its follower stays saved behind Run on instead of starting on A.
        session.Stop();
        gate.SetResult();
        await first.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Single(a.Requests);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        Assert.True(session.NeedsResume);
        Assert.Equal(["Then trim clip one"], session.QueuedRequests.Select(item => item.Request.Text));
    }

    /// <summary>r16 (decision 1): a question ends its turn (#114), so nothing is busy while it is open and Stop has nothing
    /// to end: the turn stays as it ended and the question stays open.</summary>
    [Fact]
    public async Task AQuestionEndsItsTurnSoStopLeavesItOpen()
    {
        var a = new ScriptedConnector([Asking()]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Single(session.OpenQuestions);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        var ended = session.Project.AgentThread!.Turns[0];

        session.Stop();
        Assert.Single(session.OpenQuestions);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        Assert.Equal(ended, session.Project.AgentThread!.Turns[0]);
    }

    [Fact]
    public async Task AStopHandsBackASteerItCaughtBeforeItWentOut()
    {
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([async (_, model, _) => { await gate.Task; return Completion(Reading(), model); }]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var first = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await WaitForRequestAsync(a);
        Assert.Null(await session.SteerAsync(Ask("Keep the pause", clip1), Cancellation));

        session.Stop();
        gate.SetResult();
        await first.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        // The steer never went out: it comes back on the composer line instead of vanishing.
        var refused = session.TakeRefusedRequests();
        Assert.Equal(["Keep the pause"], refused.Select(item => item.Request.Text));
        Assert.Equal([AgentChatSession.StoppedBeforeSentReason], refused.Select(item => item.Reason));
        Assert.Single(a.Requests);
    }

    [Fact]
    public async Task AStopWhileTheRequestIsBuiltSendsNothing()
    {
        var a = new ScriptedConnector([Done()]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        // The review level is read while the step's request and its digest are built: the creator stops right then.
        session.ReadReviewLevel = () =>
        {
            session.Stop();
            return AgentReviewLevel.Balanced;
        };
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Empty(a.Requests);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns[0].State);
    }

    private static (Project Project, string Clip1, string Clip2) TwoClips()
    {
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        return (ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>())),
            clips["clip1"]!.GetValue<string>(), clips["clip2"]!.GetValue<string>());
    }

    private static async Task WaitForChecksAsync(Func<int> checks, int count)
    {
        var deadline = DateTime.UtcNow + Bound;
        while (checks() < count && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.True(checks() >= count, $"Only {checks()} of {count} checks started");
    }

    [Fact]
    public async Task AStopDuringRunOnChecksKeepsEveryRowSavedBehindRunOn()
    {
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var a = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, ct) =>
        {
            await first.Task.WaitAsync(ct);
            return Completion(Done(), model);
        })
        {
            // The first send's check passes; the Run on checks wait until the test lets them finish.
            StatusProbe = async (n, _) =>
            {
                Interlocked.Increment(ref checks);
                if (n > 1) await checking.Task;
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1, clip2) = TwoClips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await WaitForRequestAsync(a);
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation));
        session.Stop();
        first.SetResult();
        await running.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Null(await session.SendAsync(Ask("Cut clip two", clip2), Cancellation).WaitAsync(Bound, Cancellation));
        Assert.Equal(["Then trim clip one", "Cut clip two"], session.QueuedRequests.Select(item => item.Request.Text));

        // Run on starts both checks; Stop lands while they run (#112). Stop holds the queue: both stay saved behind Run on.
        Assert.Null(session.ResumeQueued());
        await WaitForChecksAsync(() => Volatile.Read(ref checks), 3);
        session.Stop();
        checking.SetResult();
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.True(session.NeedsResume);
        Assert.False(session.IsBusy);
        Assert.Equal(["Then trim clip one", "Cut clip two"], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.Equal(["Then trim clip one", "Cut clip two"],
            session.Project.AgentThread!.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text));
        Assert.Empty(session.TakeRefusedRequests());
        Assert.Single(a.Requests);
    }

    [Fact]
    public async Task AFreshSendStoppedDuringItsCheckIsKeptBehindRunOn()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Done()])
        {
            StatusProbe = async (_, _) =>
            {
                entered.TrySetResult();
                await release.Task;
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var sending = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await entered.Task.WaitAsync(Bound, Cancellation);
        session.Stop();
        release.TrySetResult();
        await sending.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);

        // Stop holds the queue and never loses input (#112): one held row, or the request handed back, never nothing.
        var held = session.QueuedRequests.Select(item => item.Request.Text).ToArray();
        var handedBack = session.TakeRefusedRequests().Select(item => item.Request.Text).ToArray();
        Assert.Equal(["Tighten clip one"], held.Concat(handedBack));
        if (held.Length > 0)
        {
            Assert.True(session.NeedsResume);
            Assert.Equal(held, session.Project.AgentThread!.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text));
        }
        Assert.Empty(a.Requests);
        Assert.False(session.IsBusy);
    }

    /// <summary>r18 (S8): a reopened held queue A1, A2 on Clip 1 and B on Clip 2. Run on promotes A1 and B past A2, which
    /// waits behind A1. While both check, the saved rows the session lists for a restore keep the order they were accepted
    /// in, so an Undo then never rewrites the file as A1, B, A2.</summary>
    [Fact]
    public async Task ChecksPromotedPastAWaitingRequestKeepTheSavedOrder()
    {
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = clips["clip2"]!.GetValue<string>();
        AgentTurn Saved(string id, string text, string clip) => new(id, AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1_795_790_000),
            Ask(text, clip), "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], []);
        project = project with
        {
            AgentThread = new AgentThread($"agent-{project.Id}", AgentMode.Propose,
                [Saved("a1", "Saved A1", clip1), Saved("a2", "Saved A2", clip1), Saved("b", "Saved B", clip2)]),
        };
        var checking = 0;
        var bothChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Done(), Done(), Done()])
        {
            StatusProbe = async (_, token) =>
            {
                if (Interlocked.Increment(ref checking) == 2) bothChecking.TrySetResult();
                await release.Task.WaitAsync(token);
                return new ConnectorStatus.Ready();
            },
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        Assert.Equal(["a1", "a2", "b"], session.QueuedTurnIds);
        try
        {
            Assert.Null(session.ResumeQueued());
            await bothChecking.Task.WaitAsync(Bound, Cancellation);
            Assert.Equal(["a1", "a2", "b"], session.QueuedTurnIds);
        }
        finally { release.TrySetResult(); }
        await WaitForRequestsAsync(a, 3);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(3, a.Requests.Count);
    }

    /// <summary>r19 (W4, Astra-W3), r20 (Z3): converted steers keep their place in acceptance order. On Clip 1, R1 runs and B
    /// is queued behind it; R2 runs on Clip 2. Two steers R1 ends without taking, A1 and A2, become requests at their steers'
    /// places, behind B, which was accepted first. While B checks beside R2, the saved order is B, A1, A2; the restored file
    /// keeps it, and a reopen with Run on sends them in that order.</summary>
    [Fact]
    public async Task ConvertedSteersKeepTheirPlaceInTheSavedAndReopenedOrder()
    {
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = clips["clip2"]!.GetValue<string>();
        string[] order = ["Then trim the ending", "Keep the music low", "And trim the pause"];
        static string Message(LlmRequest request)
        {
            const string marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n";
            var at = request.Instruction.IndexOf(marker, StringComparison.Ordinal);
            if (at < 0) return request.Instruction;
            var tail = request.Instruction[(at + marker.Length)..];
            var end = tail.IndexOf('\n');
            return end < 0 ? tail : tail[..end];
        }
        string Text(string message) => order.FirstOrDefault(text => message.Contains($"\"{text}\"", StringComparison.Ordinal)) ?? message;
        var r1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var r2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            var message = Message(request);
            if (message.Contains("Tighten clip one", StringComparison.Ordinal)) await r1.Task.WaitAsync(token);
            if (message.Contains("Tighten clip two", StringComparison.Ordinal)) await r2.Task.WaitAsync(token);
            return Completion(Done(), model);
        };
        AgentChatSession? session = null;
        var held = 0;
        // The first check after R1's steers became requests is B's: it waits.
        var a = new ScriptedConnector([.. Enumerable.Repeat(reply, 6)])
        {
            StatusProbe = async (_, token) =>
            {
                var converted = session?.Project.AgentThread?.Turns.Any(turn => turn.Request.Text == "Keep the music low") == true;
                if (converted && Interlocked.Increment(ref held) == 1)
                {
                    checking.TrySetResult();
                    await release.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        // One step each, so R1 ends without taking its steers.
        session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture", stepBudget: 1);
        async Task UntilAsync(Func<bool> condition)
        {
            var deadline = DateTime.UtcNow + Bound;
            while (!condition() && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
            Assert.True(condition());
        }
        IEnumerable<string> Texts(IReadOnlyList<string> ids, Project of) =>
            ids.Select(id => of.AgentThread!.Turns.First(turn => turn.Id == id).Request.Text);
        Project reopenedProject;
        var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        Task<string?>? queued = null, parallel = null;
        try
        {
            await UntilAsync(() => a.Requests.Count == 1);
            queued = session.SendAsync(Ask(order[0], clip1), Cancellation);
            await UntilAsync(() => session.QueuedRequests.Count == 1);
            parallel = session.SendAsync(Ask("Tighten clip two", clip2), Cancellation);
            await UntilAsync(() => a.Requests.Count == 2);
            Assert.Null(await session.SteerAsync(Ask(order[1], clip1), Cancellation).WaitAsync(Bound, Cancellation));
            Assert.Null(await session.SteerAsync(Ask(order[2], clip1), Cancellation).WaitAsync(Bound, Cancellation));
            r1.TrySetResult();
            await checking.Task.WaitAsync(Bound, Cancellation);
            Assert.Equal(order, Texts(session.QueuedTurnIds, session.Project));
            // An Undo writes the saved queued rows in this order; the file keeps it and a reopen runs it.
            var rows = session.QueuedTurnIds.Select(id => session.Project.AgentThread!.Turns.First(turn => turn.Id == id)).ToArray();
            var restored = AgentTurns.ReplacingQueuedRows(AgentTurns.RecoveringAfterRelaunch(session.Project), rows, session.Project.AgentThread);
            reopenedProject = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(restored));
            Assert.Equal(order, reopenedProject.AgentThread!.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text));
        }
        finally { r1.TrySetResult(); r2.TrySetResult(); release.TrySetResult(); }
        await running.WaitAsync(Bound, Cancellation);
        await parallel!.WaitAsync(Bound, Cancellation);
        await queued!.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);

        var b = new ScriptedConnector([.. Enumerable.Repeat(reply, 3)]);
        var reopened = new AgentChatSession(reopenedProject, FixtureLoader.SharedRoot, b, "fixture");
        Assert.Equal(order, Texts(reopened.QueuedTurnIds, reopened.Project));
        Assert.Null(reopened.ResumeQueued());
        await reopened.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(order, b.Requests.Select(request => Text(Message(request))));
    }

    /// <summary>The message a request carries, read from its instruction.</summary>
    private static string MessageOf(LlmRequest request)
    {
        const string marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n";
        var at = request.Instruction.IndexOf(marker, StringComparison.Ordinal);
        if (at < 0) return request.Instruction;
        var tail = request.Instruction[(at + marker.Length)..];
        var end = tail.IndexOf('\n');
        return end < 0 ? tail : tail[..end];
    }

    private static string[] SentTexts(ScriptedConnector connector, IEnumerable<string> texts) =>
        [.. connector.Requests.Select(MessageOf)
            .Select(message => texts.FirstOrDefault(text => message.Contains($"\"{text}\"", StringComparison.Ordinal)))
            .OfType<string>()];

    private static string[] QueuedRowTexts(Project project) =>
        [.. (project.AgentThread?.Turns ?? []).Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text)];

    private async Task UntilAsync(Func<bool> condition)
    {
        var deadline = DateTime.UtcNow + Bound;
        while (!condition() && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.True(condition());
    }

    /// <summary>r20 Z3 (X4): two conversion waves wait for the same clip in the order their steers were accepted. S1 steers
    /// the Clip 1 run and S2 the Clip 2 run, both aimed at Clip 3, where a long run then starts. Clip 2 ends first, then Clip
    /// 1: the queue, the saved file and the runs after Clip 3 frees all go S1, S2.</summary>
    [Fact]
    public async Task TwoConversionWavesWaitInTheOrderTheirSteersWereAccepted()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var clip3 = fixture["clip3"]!.GetValue<string>();
        string[] steers = ["Add the title", "Change that title to blue"];
        var r1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var r2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var r3 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            var message = MessageOf(request);
            if (message.Contains("Tighten clip one", StringComparison.Ordinal)) await r1.Task.WaitAsync(token);
            if (message.Contains("Tighten clip two", StringComparison.Ordinal)) await r2.Task.WaitAsync(token);
            if (message.Contains("Rework clip three", StringComparison.Ordinal)) await r3.Task.WaitAsync(token);
            return Completion(Done(), model);
        };
        var connector = new ScriptedConnector([.. Enumerable.Repeat(reply, 5)]);
        // One step each, so a run ends without taking its steers.
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        Task<string?>? one = null, two = null, three = null;
        try
        {
            one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 1);
            Assert.Null(await session.SteerAsync(Ask(steers[0], clip3), Cancellation).WaitAsync(Bound, Cancellation));
            two = session.SendAsync(Ask("Tighten clip two", clip2), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 2);
            Assert.Null(await session.SteerAsync(Ask(steers[1], clip3), Cancellation).WaitAsync(Bound, Cancellation));
            three = session.SendAsync(Ask("Rework clip three", clip3), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 3);
            r2.TrySetResult();
            await UntilAsync(() => session.QueuedTurnIds.Count == 1);
            r1.TrySetResult();
            await UntilAsync(() => session.QueuedTurnIds.Count == 2);
            Assert.Equal(steers, session.QueuedTurnIds.Select(id => session.Project.AgentThread!.Turns.First(turn => turn.Id == id).Request.Text));
            Assert.Equal(steers, QueuedRowTexts(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project))));
        }
        finally { r1.TrySetResult(); r2.TrySetResult(); r3.TrySetResult(); }
        await one!.WaitAsync(Bound, Cancellation);
        await two!.WaitAsync(Bound, Cancellation);
        await three!.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(steers, SentTexts(connector, steers));
    }

    /// <summary>Holds the next connector check once armed, and says when it is held.</summary>
    private sealed class CheckHold
    {
        private int armed;
        public TaskCompletionSource Held { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public TaskCompletionSource Release { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public void Arm() => Interlocked.Exchange(ref armed, 1);
        public async Task<ConnectorStatus> CheckAsync(CancellationToken token)
        {
            if (Interlocked.Exchange(ref armed, 0) == 1)
            {
                Held.TrySetResult();
                await Release.Task.WaitAsync(token);
            }
            return new ConnectorStatus.Ready();
        }
    }

    /// <summary>r20 Z3 (X5, Y3): a check Stop catches and a converted steer wait in acceptance order, live, in the saved file
    /// and after a reopen. With <paramref name="steerFirst"/>, the steer S (aimed at Clip 2, taken by the Clip 1 run) is
    /// accepted before B, the Clip 2 request promoted into its check (X5); otherwise the request Q is accepted first and the
    /// steer overtakes nothing (Y3). Stop catches the check; Run on, and a save, reopen and Run on, send the same order.</summary>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ACaughtCheckAndAConvertedSteerKeepOneOrderThroughStopAndReopen(bool steerFirst)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        const string steer = "Keep the music low", waiting = "Then trim the ending";
        string[] order = steerFirst ? [steer, waiting] : [waiting, steer];
        var r1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var r2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            var message = MessageOf(request);
            if (message.Contains("Tighten clip one", StringComparison.Ordinal)) await r1.Task.WaitAsync(token);
            if (message.Contains("Tighten clip two", StringComparison.Ordinal)) await r2.Task.WaitAsync(token);
            return Completion(Done(), model);
        };
        var hold = new CheckHold();
        var connector = new ScriptedConnector([.. Enumerable.Repeat(reply, 6)]) { StatusProbe = (_, token) => hold.CheckAsync(token) };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        Task<string?>? one = null, two = null, queued = null;
        Project saved;
        try
        {
            one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 1);
            // The steer aims at Clip 2 before anything runs there, so the Clip 1 run takes it.
            if (steerFirst) Assert.Null(await session.SteerAsync(Ask(steer, clip2), Cancellation).WaitAsync(Bound, Cancellation));
            two = session.SendAsync(Ask("Tighten clip two", clip2), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 2);
            queued = session.SendAsync(Ask(waiting, clip2), Cancellation);
            await UntilAsync(() => session.QueuedRequests.Count == 1);
            // Clip 2's run ends; the waiting request is promoted into a check that stays out.
            hold.Arm();
            r2.TrySetResult();
            await hold.Held.Task.WaitAsync(Bound, Cancellation);
            // Without a run on Clip 2, a steer goes to the Clip 1 run (Y3: accepted after the check's request).
            if (!steerFirst) Assert.Null(await session.SteerAsync(Ask(steer, clip2), Cancellation).WaitAsync(Bound, Cancellation));
            r1.TrySetResult();
            await UntilAsync(() => session.Project.AgentThread!.Turns.Any(turn => turn.Request.Text == steer && turn.State == AgentTurnState.Queued));
            Assert.Equal(order, session.QueuedTurnIds.Select(id => session.Project.AgentThread!.Turns.First(turn => turn.Id == id).Request.Text));
            session.Stop();
        }
        finally { hold.Release.TrySetResult(); r1.TrySetResult(); r2.TrySetResult(); }
        await one!.WaitAsync(Bound, Cancellation);
        await two!.WaitAsync(Bound, Cancellation);
        await queued!.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(order, session.QueuedTurnIds.Select(id => session.Project.AgentThread!.Turns.First(turn => turn.Id == id).Request.Text));
        // The saved file as it is, with no Undo rewriting its rows first.
        saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        Assert.Equal(order, QueuedRowTexts(saved));
        var sentBefore = connector.Requests.Count;
        Assert.Null(session.ResumeQueued());
        await UntilAsync(() => connector.Requests.Count == sentBefore + 2);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(order, SentTexts(connector, order).TakeLast(2));

        var again = new ScriptedConnector([.. Enumerable.Repeat(reply, 3)]);
        var reopened = new AgentChatSession(saved, FixtureLoader.SharedRoot, again, "fixture");
        Assert.Equal(order, reopened.QueuedTurnIds.Select(id => reopened.Project.AgentThread!.Turns.First(turn => turn.Id == id).Request.Text));
        Assert.Null(reopened.ResumeQueued());
        await reopened.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(order, SentTexts(again, order));
    }

    /// <summary>r21 A7 (GATE2): a steer goes to the run working on its clip now. Run A, admitted on Clip 1, is steered to Clip 2
    /// and that steer goes out; run B then works on Clip 3. A steer on Clip 2 reaches A's next request, not B.</summary>
    [Fact]
    public async Task ASteerReachesTheRunWorkingOnItsClipNow()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var clip3 = fixture["clip3"]!.GetValue<string>();
        var reading = JsonNode.Parse("""{"say":"Reading the clips.","calls":[{"tool":"read_clips","args":{}}],"done":false}""")!;
        var a1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var b = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            if (MessageOf(request).Contains("Rework clip three", StringComparison.Ordinal))
            {
                await b.Task.WaitAsync(token);
                return Completion(Done(), model);
            }
            switch (Interlocked.Increment(ref calls))
            {
                case 1: await a1.Task.WaitAsync(token); return Completion(reading.DeepClone(), model);
                case 2: await a2.Task.WaitAsync(token); return Completion(reading.DeepClone(), model);
                default: return Completion(Done(), model);
            }
        };
        var connector = new ScriptedConnector([.. Enumerable.Repeat(reply, 6)]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        Task<string?>? one = null, three = null;
        try
        {
            one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 1);
            Assert.Null(await session.SteerAsync(Ask("Move to clip two", clip2), Cancellation).WaitAsync(Bound, Cancellation));
            a1.TrySetResult();
            await UntilAsync(() => connector.Requests.Count == 2);
            Assert.Equal([new AgentChatScope.Clip(clip2)], session.RunningTurns.Select(turn => turn.Scope));
            three = session.SendAsync(Ask("Rework clip three", clip3), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 3);
            Assert.Null(await session.SteerAsync(Ask("Add the title", clip2), Cancellation).WaitAsync(Bound, Cancellation));
        }
        finally { a1.TrySetResult(); a2.TrySetResult(); b.TrySetResult(); }
        await one!.WaitAsync(Bound, Cancellation);
        await three!.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Contains(connector.Requests, request => request.Instruction.Contains("Add the title", StringComparison.Ordinal) &&
            MessageOf(request).Contains("Tighten clip one", StringComparison.Ordinal));
        Assert.DoesNotContain(connector.Requests, request => MessageOf(request).Contains("Add the title", StringComparison.Ordinal));
    }

    /// <summary>r21 A3 (AA4): a running answer keeps its question answered, even across Undo. Clip 1's question is answered;
    /// a steer moves the answer to Clip 2 and goes out, then a restore drops the answer's row while step 2 is out. The question
    /// reads open again, but the answer still runs: a message typed on Clip 1 waits as an ordinary message, and nothing else
    /// goes out until the answer's step ends.</summary>
    [Fact]
    public async Task ARunningAnswerKeepsItsQuestionAnsweredAfterASteerAndARestore()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var a1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            switch (Interlocked.Increment(ref calls))
            {
                case 1: return Completion(Asking(), model);
                case 2: await a1.Task.WaitAsync(token); return Completion(Reading(), model);
                case 3: await a2.Task.WaitAsync(token); return Completion(Done(), model);
                default: return Completion(Done(), model);
            }
        };
        var connector = new ScriptedConnector([.. Enumerable.Repeat(reply, 6)]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(Ask("Pick the tone", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        var card = Assert.Single(session.OpenQuestions);
        var snapshot = session.Project;
        var answering = session.SendAsync(Ask("Crisp", clip1), Cancellation, answering: card.Turn);
        Task<string?>? typed = null;
        try
        {
            await UntilAsync(() => connector.Requests.Count == 2);
            Assert.Null(await session.SteerAsync(Ask("Move to clip two", clip2), Cancellation).WaitAsync(Bound, Cancellation));
            a1.TrySetResult();
            await UntilAsync(() => connector.Requests.Count == 3);
            session.UpdateProject(snapshot);
            Assert.Equal([card.Turn], session.OpenQuestions.Select(open => open.Turn));
            Assert.Equal(new AgentChatScope.Clip(clip2), session.AnsweringScope(card.Turn));
            typed = session.SendAsync(Ask("Make it warmer.", clip1), Cancellation);
            // The answer has moved to Clip 2, so Clip 1 is free: the new message goes out, and it is not another answer.
            await UntilAsync(() => connector.Requests.Count == 4);
            Assert.False(session.IsAnswerWaiting(card.Turn));
            Assert.Empty(session.QueuedTurnIds);
        }
        finally { a1.TrySetResult(); a2.TrySetResult(); }
        await answering.WaitAsync(Bound, Cancellation);
        await typed!.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Null(session.AnsweringScope(card.Turn));
        Assert.Equal(4, connector.Requests.Count);
        Assert.Contains("Make it warmer.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>r21 A1 (BB2, AA2): a check that passes without Stop still starts in acceptance order. With
    /// <paramref name="steerFirst"/>, the steer S (taken by the Clip 1 run) was accepted before Q, the Clip 2 request whose
    /// check is out when S converts: Q's check passes, Q yields and S goes first. Otherwise Q was accepted first and goes
    /// first. Either way the agent gets them in the order a file saved while the check was out says.</summary>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task APassedCheckStartsInTheSavedOrder(bool steerFirst)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        const string steer = "Keep the music low", waiting = "Then trim the ending";
        string[] order = steerFirst ? [steer, waiting] : [waiting, steer];
        var r1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var r2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            var message = MessageOf(request);
            if (message.Contains("Tighten clip one", StringComparison.Ordinal)) await r1.Task.WaitAsync(token);
            if (message.Contains("Tighten clip two", StringComparison.Ordinal)) await r2.Task.WaitAsync(token);
            return Completion(Done(), model);
        };
        var hold = new CheckHold();
        var connector = new ScriptedConnector([.. Enumerable.Repeat(reply, 6)]) { StatusProbe = (_, token) => hold.CheckAsync(token) };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        Task<string?>? one = null, two = null, queued = null;
        try
        {
            one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 1);
            if (steerFirst) Assert.Null(await session.SteerAsync(Ask(steer, clip2), Cancellation).WaitAsync(Bound, Cancellation));
            two = session.SendAsync(Ask("Tighten clip two", clip2), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 2);
            queued = session.SendAsync(Ask(waiting, clip2), Cancellation);
            await UntilAsync(() => session.QueuedRequests.Count == 1);
            hold.Arm();
            r2.TrySetResult();
            await hold.Held.Task.WaitAsync(Bound, Cancellation);
            if (!steerFirst) Assert.Null(await session.SteerAsync(Ask(steer, clip2), Cancellation).WaitAsync(Bound, Cancellation));
            r1.TrySetResult();
            await UntilAsync(() => session.Project.AgentThread!.Turns.Any(turn => turn.Request.Text == steer && turn.State == AgentTurnState.Queued));
            var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
            Assert.Equal(order, QueuedRowTexts(saved));
            Assert.Equal(order, session.QueuedTurnIds.Select(id => session.Project.AgentThread!.Turns.First(turn => turn.Id == id).Request.Text));
        }
        finally { hold.Release.TrySetResult(); r1.TrySetResult(); r2.TrySetResult(); }
        await one!.WaitAsync(Bound, Cancellation);
        await two!.WaitAsync(Bound, Cancellation);
        await queued!.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(order, SentTexts(connector, order));
    }

    /// <summary>r22 B1 (DD1, YIELD1): B starts its check at once on a free Clip 2, so it has no saved row, and C waits behind it.
    /// While B checks, the Clip 1 run ends and converts the earlier steer S on Clip 2. B passes and yields to S, and is saved as
    /// it goes back, before C: the file, the waiting rows and a reopen all say S, B, C. With <paramref name="full"/>, the chat
    /// can't hold B's row, so B comes back with the chat-full reason instead of waiting in memory only, and is never sent.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AYieldedRequestIsSavedBeforeTheNextOne(bool full)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        const string steer = "Keep the music low", direct = "Tighten clip two", follower = "Then trim the ending";
        string[] all = [steer, direct, follower];
        var r1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bHeld = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sHeld = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            if (MessageOf(request).Contains("Tighten clip one", StringComparison.Ordinal)) await r1.Task.WaitAsync(token);
            return Completion(Done(), model);
        };
        var connector = new ScriptedConnector([.. Enumerable.Repeat(reply, 8)])
        {
            // Check 2 is B's, check 3 is S's once B has yielded.
            StatusProbe = async (_, token) =>
            {
                switch (Interlocked.Increment(ref checks))
                {
                    case 2: bHeld.TrySetResult(); await bCheck.Task.WaitAsync(token); break;
                    case 3: sHeld.TrySetResult(); await sCheck.Task.WaitAsync(token); break;
                }
                return new ConnectorStatus.Ready();
            },
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        Task<string?>? one = null, two = null, three = null;
        try
        {
            one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 1);
            Assert.Null(await session.SteerAsync(Ask(steer, clip2), Cancellation).WaitAsync(Bound, Cancellation));
            two = session.SendAsync(Ask(direct, clip2), Cancellation);
            await bHeld.Task.WaitAsync(Bound, Cancellation);
            three = session.SendAsync(Ask(follower, clip2), Cancellation);
            await UntilAsync(() => session.QueuedRequests.Count == 1);
            r1.TrySetResult();
            await UntilAsync(() => QueuedRowTexts(session.Project).Contains(steer));
            Assert.Equal([steer, follower], QueuedRowTexts(session.Project));
            if (full)
            {
                // The chat fills to 40 bytes under its limit: S and C keep their rows, and B's can't be added.
                var current = session.Project;
                var thread = current.AgentThread!;
                var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1), new("", []), "claude-code", "fixture",
                    "Padded.", [], AgentTurnState.Pending, [], [], [], CompletedAt: DateTimeOffset.FromUnixTimeSeconds(1));
                var padded = thread with { Turns = [pad, .. thread.Turns] };
                var size = AgentThreadWire.Size(padded);
                padded = padded with { Turns = [pad with { Request = new(new string('x', AgentThreadWire.MaxBytes - 40 - size), []) }, .. thread.Turns] };
                session.UpdateProject(current with { AgentThread = padded });
            }
            bCheck.TrySetResult();
            await sHeld.Task.WaitAsync(Bound, Cancellation);
            string[] waiting = full ? [steer, follower] : all;
            var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
            Assert.Equal(waiting, QueuedRowTexts(saved));
            Assert.Equal(waiting, session.QueuedTurnIds.Select(id => session.Project.AgentThread!.Turns.First(turn => turn.Id == id).Request.Text));
            if (full)
            {
                var refused = Assert.Single(session.TakeRefusedRequests());
                Assert.Equal((direct, AgentChatSession.ChatFullReason), (refused.Request.Text, refused.Reason));
            }
            else
            {
                // A reopen of that file sends S, then B, then C.
                var reopened = new ScriptedConnector([.. Enumerable.Repeat<ScriptedConnector.Reply>((_, model, _) => Task.FromResult(Completion(Done(), model)), 4)]);
                var again = new AgentChatSession(saved, FixtureLoader.SharedRoot, reopened, "fixture", stepBudget: 1);
                Assert.Null(again.ResumeQueued());
                await UntilAsync(() => reopened.Requests.Count == 3);
                await again.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                Assert.Equal(all, SentTexts(reopened, all));
            }
        }
        finally { r1.TrySetResult(); bCheck.TrySetResult(); sCheck.TrySetResult(); }
        await one!.WaitAsync(Bound, Cancellation);
        await two!.WaitAsync(Bound, Cancellation);
        await three!.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        if (full) Assert.DoesNotContain(direct, SentTexts(connector, all));
        else Assert.Equal(all, SentTexts(connector, all));
    }

    /// <summary>r22 B4 (DD2): a caller's cancellation and a passing check race. B checks at once on a free Clip 2 with its own
    /// token; the Clip 1 run converts the earlier steer S meanwhile. B's token is cancelled, and while the cancellation is
    /// starting, B's check passes and B yields to S. The cancellation still takes B out with its saved row and quotes it once;
    /// only S is sent on Clip 2, even after S finishes. S is held in its own check until the cancellation has returned (r23
    /// C5), so B can't be promoted again before the decision is read.</summary>
    [Fact]
    public async Task ACancellationRacingAYieldStillTakesTheRequestOut()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var (project, clip1) = Clips();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        const string steer = "Keep the music low", direct = "Tighten clip two";
        var r1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bHeld = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var bCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sHeld = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        ScriptedConnector.Reply reply = async (request, model, token) =>
        {
            if (MessageOf(request).Contains("Tighten clip one", StringComparison.Ordinal)) await r1.Task.WaitAsync(token);
            return Completion(Done(), model);
        };
        var connector = new ScriptedConnector([.. Enumerable.Repeat(reply, 6)])
        {
            StatusProbe = async (_, token) =>
            {
                switch (Interlocked.Increment(ref checks))
                {
                    case 2: bHeld.TrySetResult(); await bCheck.Task.WaitAsync(token); break;
                    case 3: sHeld.TrySetResult(); await sCheck.Task.WaitAsync(token); break;
                }
                return new ConnectorStatus.Ready();
            },
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        using var own = CancellationTokenSource.CreateLinkedTokenSource(Cancellation);
        Task<string?>? one = null, two = null;
        try
        {
            one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
            await UntilAsync(() => connector.Requests.Count == 1);
            Assert.Null(await session.SteerAsync(Ask(steer, clip2), Cancellation).WaitAsync(Bound, Cancellation));
            two = session.SendAsync(Ask(direct, clip2), own.Token);
            await bHeld.Task.WaitAsync(Bound, Cancellation);
            r1.TrySetResult();
            await UntilAsync(() => QueuedRowTexts(session.Project).Contains(steer));
            var raced = 0;
            session.CancellingRequest = _ =>
            {
                if (Interlocked.Exchange(ref raced, 1) == 1) return;
                // The barrier: B's check passes and B yields before the cancellation decides anything.
                bCheck.TrySetResult();
                Assert.True(SpinWait.SpinUntil(() => session.QueuedRequests.Any(queued => queued.Request.Text == direct), Bound));
            };
            await Task.Run(own.Cancel, Cancellation);
            session.CancellingRequest = null;
            Assert.Equal(1, raced);
            // The decision, read while S still holds Clip 2 in its check: B is out of the queue and the file, quoted once.
            await sHeld.Task.WaitAsync(Bound, Cancellation);
            Assert.DoesNotContain(session.QueuedRequests, queued => queued.Request.Text == direct);
            Assert.DoesNotContain(direct, QueuedRowTexts(session.Project));
            var quoted = session.TakeRefusedRequests().Where(item => item.Request.Text == direct).ToArray();
            Assert.Equal(AgentChatSession.StoppedBeforeSentReason, Assert.Single(quoted).Reason);
            // Its saved row left with it, so the quote names no row (r23 FF5).
            Assert.Null(Assert.Single(quoted).SourceTurnId);
            sCheck.TrySetResult();
        }
        finally { r1.TrySetResult(); bCheck.TrySetResult(); sCheck.TrySetResult(); }
        await one!.WaitAsync(Bound, Cancellation);
        try { await two!.WaitAsync(Bound, Cancellation); } catch (OperationCanceledException) { }
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal([steer], SentTexts(connector, [steer, direct]));
        Assert.DoesNotContain(session.TakeRefusedRequests(), item => item.Request.Text == direct);
        Assert.DoesNotContain(direct, QueuedRowTexts(session.Project));
        Assert.Empty(session.QueuedRequests);
    }

    [Fact]
    public async Task SavedRequestsTakeTheirOrderFromTheFileBeforeAnyNewSend()
    {
        var (project, clip1) = Clips();
        project = project with
        {
            AgentThread = new AgentThread($"agent-{project.Id}", AgentMode.Propose,
            [
                new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1_795_790_000), Ask("Saved A", clip1),
                    "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], []),
            ]),
        };
        var a = new ScriptedConnector([Done()])
        {
            StatusProbe = (_, _) => Task.FromResult<ConnectorStatus>(new ConnectorStatus.Unavailable("Down for a moment.")),
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        Assert.Null(await session.SendAsync(Ask("New B", clip1), Cancellation).WaitAsync(Bound, Cancellation));
        Assert.Equal(["Saved A", "New B"], session.QueuedRequests.Select(item => item.Request.Text));

        // Both checks fail, B's first or not: the hand-back keeps the file's order ahead of the new send (#112).
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(["Saved A", "New B"], session.TakeRefusedRequests().Select(item => item.Request.Text));
    }

    public enum TerminalOutcome { Done, Question, Failed, Unavailable }

    /// <summary>Stop's invariant (#112), walked through every terminal outcome: the composer's Stop lands from the save that
    /// ends the turn, with a steer still waiting. Nothing reaches the agent after it, no pause registers, the chat ends idle
    /// and unlocked, and the steer comes back on the composer line.</summary>
    [Theory]
    [InlineData(TerminalOutcome.Done)]
    [InlineData(TerminalOutcome.Question)]
    [InlineData(TerminalOutcome.Failed)]
    [InlineData(TerminalOutcome.Unavailable)]
    public async Task AStopFromTheTerminalSaveStartsNothingAndHandsBackTheSteer(TerminalOutcome outcome)
    {
        var replying = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var stops = 0;
        var firstReply = outcome switch
        {
            TerminalOutcome.Done => Done(),
            TerminalOutcome.Question => Asking(),
            _ => Reading(),
        };
        var a = new ScriptedConnector(
        [
            async (_, model, ct) =>
            {
                await replying.Task.WaitAsync(ct);
                if (outcome == TerminalOutcome.Failed) throw new InvalidOperationException("The reply broke.");
                return Completion(firstReply, model);
            },
            (_, model, _) => Task.FromResult(Completion(Done(), model)),
        ])
        {
            // The send's own check passes; in the Unavailable case the step boundary's check finds the agent down.
            StatusProbe = (n, _) => Task.FromResult<ConnectorStatus>(n > 1 && outcome == TerminalOutcome.Unavailable
                ? new ConnectorStatus.Unavailable("Down for a moment.") : new ConnectorStatus.Ready()),
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture",
            stepBudget: outcome == TerminalOutcome.Unavailable ? 2 : 1);
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.FirstOrDefault(turn => turn.Request.Text == "Tighten clip one") is not { } row) return;
            var ended = row.State is not AgentTurnState.Running and not AgentTurnState.Queued;
            var asked = row.State == AgentTurnState.Running && row.Summary.Contains("Which tone?", StringComparison.Ordinal);
            if ((ended || asked) && Interlocked.Exchange(ref stops, 1) == 0) session.Stop();
        };
        var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await WaitForRequestAsync(a);
        Assert.Null(await session.SteerAsync(Ask("Keep the music low", clip1), Cancellation).WaitAsync(Bound, Cancellation));
        replying.SetResult();
        await running.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(1, stops);
        Assert.Single(a.Requests);
        Assert.Empty(session.OpenQuestions);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        Assert.Empty(session.QueuedRequests);
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Running);
        Assert.Equal([("Keep the music low", AgentChatSession.StoppedBeforeSentReason)],
            session.TakeRefusedRequests().Select(item => (item.Request.Text, item.Reason)));
    }

    [Fact]
    public async Task ACheckThatFailsHandsBackItsQueuedRequestAndTheNextRuns()
    {
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var a = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, ct) =>
        {
            if (Interlocked.Increment(ref calls) == 1) await first.Task.WaitAsync(ct);
            return Completion(Done(), model);
        })
        {
            // The first follower's check finds the agent down for a moment; the next one's finds it back.
            StatusProbe = (n, _) => Task.FromResult<ConnectorStatus>(n == 2 ? new ConnectorStatus.Unavailable("Down for a moment.") : new ConnectorStatus.Ready()),
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await WaitForRequestAsync(a);
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation));
        Assert.Null(await session.SendAsync(Ask("Then cut the intro", clip1), Cancellation).WaitAsync(Bound, Cancellation));
        first.SetResult();
        await running.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);

        // The saved request whose check failed comes back with a reason (#112); the next one still runs.
        Assert.Equal([("Then trim clip one", AgentChatSession.CheckFailedReason)],
            session.TakeRefusedRequests().Select(item => (item.Request.Text, item.Reason)));
        Assert.Equal(2, a.Requests.Count);
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Then trim clip one");
    }

    [Fact]
    public async Task AStopWhileASendIsBeingAcceptedSendsNothingAndHoldsIt()
    {
        var a = new ScriptedConnector([Done()]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        // Stop lands after admission and before the request launches (#112): it still fences it.
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation, onAccepted: session.Stop).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Empty(a.Requests);
        Assert.False(session.IsBusy);
        Assert.True(session.NeedsResume);
        Assert.Equal(["Tighten clip one"], session.QueuedRequests.Select(item => item.Request.Text));
    }

    [Fact]
    public async Task AStopAtAcceptanceSavesTheHeldRequestAndReleasesThePin()
    {
        var a = new ScriptedConnector([Done()]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation, onAccepted: session.Stop).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Empty(a.Requests);
        // Held behind Run on, the request is saved, and nothing stays pinned (#112).
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        Assert.Contains(session.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued && turn.Request.Text == "Tighten clip one");
        var reopened = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, a, "fixture");
        Assert.True(reopened.NeedsResume);
        Assert.Equal(["Tighten clip one"], reopened.QueuedRequests.Select(item => item.Request.Text));
    }

    [Fact]
    public async Task AFaultInAStoppedCheckStillSettlesTheChatIdle()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Done()])
        {
            // The model list arrives, Stop lands, and then an unexpected value in it throws (#112).
            StatusProbe = async (_, _) =>
            {
                entered.TrySetResult();
                await release.Task;
                throw new InvalidOperationException("The model list had a malformed id.");
            },
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var sending = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await entered.Task.WaitAsync(Bound, Cancellation);
        session.Stop();
        release.TrySetResult();
        await sending.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.False(session.IsBusy);
        Assert.False(session.IsRunning);
        Assert.Null(session.Binding);
        Assert.Empty(a.Requests);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AStopInTheLastGapBeforeAnAnswerStartsKeepsItOnceAndTheQuestionOpen(bool checkPasses)
    {
        var probing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var held = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Asking(), Done()])
        {
            StatusProbe = async (count, _) =>
            {
                if (count == 1) return new ConnectorStatus.Ready();
                // The answer's check is done only once another clip's save holds the commit gate.
                probing.TrySetResult();
                await held.Task;
                checkedGate.TrySetResult();
                return checkPasses ? new ConnectorStatus.Ready() : new ConnectorStatus.Unavailable("Claude Code isn't running.");
            },
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        Assert.Null(await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation));
        var question = Assert.Single(session.OpenQuestions);
        var commitGate = typeof(AgentChatSession).GetField("commitGate", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!.GetValue(session)!;
        using var release = new ManualResetEventSlim(false);
        var answering = session.SendAsync(Ask("Crisp", clip1), Cancellation, answering: question.Turn);
        await probing.Task.WaitAsync(Bound, Cancellation);
        var holding = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var holder = Task.Factory.StartNew(() =>
        {
            lock (commitGate)
            {
                holding.TrySetResult();
                return release.Wait(Bound);
            }
        }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        try
        {
            await holding.Task.WaitAsync(Bound, Cancellation);
            held.TrySetResult();
            // The check has finished and the start waits for the commit gate. The request stays running across that wait.
            await checkedGate.Task.WaitAsync(Bound, Cancellation);
            var deadline = DateTime.UtcNow + TimeSpan.FromMilliseconds(400);
            while (DateTime.UtcNow < deadline)
            {
                Assert.True(session.IsRunning, "The answer left IsRunning while it waited for the commit gate.");
                await Task.Delay(20, Cancellation);
            }
            session.Stop();
        }
        finally { release.Set(); }
        Assert.True(await holder.WaitAsync(Bound, Cancellation), "The commit gate holder timed out before Stop landed.");
        await answering.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.False(session.IsBusy);
        // r16 (decision 1): a stopped answer is held behind Run on with its question, and one whose check failed comes back
        // in the quote. Either way it is kept exactly once, and the question stays open.
        var waiting = session.QueuedRequests.Count(item => item.Request.Text == "Crisp");
        var quoted = session.TakeRefusedRequests().Count(item => item.Request.Text == "Crisp");
        Assert.Equal(1, waiting + quoted);
        if (checkPasses) Assert.True(session.IsAnswerWaiting(question.Turn));
        Assert.Equal(question.Turn, Assert.Single(session.OpenQuestions).Turn);
        Assert.NotEqual(AgentTurnState.Running, session.Project.AgentThread!.Turns.Single(turn => turn.Id == question.TurnId).State);
        Assert.Single(a.Requests);
    }

    /// <summary>r16 (decision 1): a question ends its turn (#114); a Stop that lands in that turn's finishing save still
    /// catches the run, so the turn ends stopped with no card and the chat is idle.</summary>
    [Fact]
    public async Task AStopWhileAQuestionIsBeingSavedEndsItAndLeavesTheChatIdle()
    {
        var replied = 0;
        var stops = 0;
        var a = new ScriptedConnector([(_, model, _) =>
        {
            Volatile.Write(ref replied, 1);
            return Task.FromResult(Completion(Asking(), model));
        }]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        // The composer's Stop lands from the save that ends the turn with its question.
        session.OnChange = () =>
        {
            if (Volatile.Read(ref replied) == 1 && session.Project.AgentThread?.Turns.LastOrDefault() is { CompletedAt: not null } row &&
                row.Summary.Contains("Which tone?", StringComparison.Ordinal) && Interlocked.Exchange(ref stops, 1) == 0)
                session.Stop();
        };
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(1, stops);
        Assert.Empty(session.OpenQuestions);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        Assert.NotEqual(AgentTurnState.Running, session.Project.AgentThread!.Turns[^1].State);
    }

    [Fact]
    public async Task AStopDuringAStepCheckNeverWaitsForApproval()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Reading(), Done()])
        {
            // The second step's check waits until the test has stopped the turn.
            StatusProbe = async (count, _) =>
            {
                if (count == 2)
                {
                    entered.TrySetResult();
                    await release.Task;
                }
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var first = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await entered.Task.WaitAsync(Bound, Cancellation);
        // The check will now find metered billing, but the creator stopped the turn while it ran.
        a.AuthMethod = "api_key";
        session.Stop();
        release.SetResult();
        await first.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Null(session.ApprovalBanner);
        Assert.Null(session.NeededApproval);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns[0].State);
        Assert.Single(a.Requests);
    }

    [Fact]
    public async Task AnAllowThatLandsBeforeAnApprovalStopJoinsItsListResumesIt()
    {
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([
            async (_, model, _) => { await gate.Task; return Completion(Reading(), model); },
            (_, model, _) => Task.FromResult(Completion(Done(), model)),
            (_, model, _) => Task.FromResult(Completion(Done(), model)),
        ]);
        var (project, clip1) = Clips();
        AgentChatSession? session = null;
        var armed = true;
        // The run's end reads the clock under the session's locks, after the step's check published its wait and before the
        // turn joins the approval-stopped list: the creator's Allow lands exactly there.
        session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture", now: () =>
        {
            if (armed && session?.NeededApproval is { } approval)
            {
                armed = false;
                Assert.Null(session.RespondAsync(approval, true).GetAwaiter().GetResult());
            }
            return DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        });
        var first = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await WaitForRequestAsync(a);
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));
        // Billing is metered from the second step on, so that step's check asks for approval.
        a.AuthMethod = "api_key";
        gate.SetResult();
        await first.WaitAsync(Bound, Cancellation);
        var deadline = DateTime.UtcNow + Bound;
        while ((session.IsBusy || a.Requests.Count < 3) && DateTime.UtcNow < deadline) await Task.Delay(5, Cancellation);
        Assert.False(armed);
        // The stopped turn saw the thread approved and resumed itself, then the follower ran.
        Assert.Equal(3, a.Requests.Count);
        Assert.Null(session.ApprovalBanner);
        Assert.All(session.Project.AgentThread!.Turns, turn => Assert.Equal(AgentTurnState.Kept, turn.State));
    }

    /// <summary>A request promoted from a failed check is already running when that check notifies, so Stop catches it.</summary>
    [Fact]
    public async Task APromotedRequestIsRunningWhenTheFailedCheckNotifies()
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var a = new ScriptedConnector([Done(), Done()])
        {
            StatusProbe = async (_, token) =>
            {
                if (Interlocked.Increment(ref checks) == 1)
                {
                    await release.Task.WaitAsync(token);
                    return new ConnectorStatus.Unavailable("Claude Code isn't running.");
                }
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var watch = 0;
        bool? running = null;
        var saw = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        session.OnChange = () =>
        {
            if (Volatile.Read(ref watch) == 0 || running is not null) return;
            if (session.QueuedRequests.Any(item => item.Request.Text == "Trim B") || a.Requests.Count != 0) return;
            running = session.IsRunning && session.Activity.StoppableRequestCount >= 1;
            saw.TrySetResult();
            session.Stop();
        };
        var sending = session.SendAsync(Ask("Tighten A", clip1), Cancellation);
        await UntilChecksAsync(1);
        Assert.Null(await session.SendAsync(Ask("Trim B", clip1), Cancellation).WaitAsync(Bound, Cancellation));
        Assert.Contains(session.QueuedRequests, item => item.Request.Text == "Trim B");
        Volatile.Write(ref watch, 1);
        release.TrySetResult();
        await saw.Task.WaitAsync(Bound, Cancellation);
        Assert.True(running);
        await sending.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Empty(a.Requests);

        async Task UntilChecksAsync(int count)
        {
            var deadline = DateTime.UtcNow + Bound;
            while (Volatile.Read(ref checks) < count && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
            Assert.True(Volatile.Read(ref checks) >= count);
        }
    }

    /// <summary>A request that has finished its check and is waiting for the commit gate is still running.</summary>
    [Fact]
    public async Task ARequestStaysRunningWhileItWaitsForTheCommitGate()
    {
        var probing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var held = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var leftProbe = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Done()])
        {
            StatusProbe = async (_, _) =>
            {
                probing.TrySetResult();
                await held.Task;
                leftProbe.TrySetResult();
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var sending = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await probing.Task.WaitAsync(Bound, Cancellation);
        var commitGate = typeof(AgentChatSession).GetField("commitGate", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!.GetValue(session)!;
        using var release = new ManualResetEventSlim(false);
        var holding = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var holder = Task.Factory.StartNew(() =>
        {
            lock (commitGate)
            {
                holding.TrySetResult();
                return release.Wait(Bound);
            }
        }, CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        try
        {
            await holding.Task.WaitAsync(Bound, Cancellation);
            held.TrySetResult();
            await leftProbe.Task.WaitAsync(Bound, Cancellation);
            var idle = session.WaitUntilIdleAsync(Cancellation);
            var deadline = DateTime.UtcNow + TimeSpan.FromMilliseconds(400);
            while (DateTime.UtcNow < deadline)
            {
                Assert.True(session.IsRunning, "The request left IsRunning while it waited for the commit gate.");
                Assert.False(idle.IsCompleted);
                await Task.Delay(20, Cancellation);
            }
            release.Set();
            Assert.True(await holder.WaitAsync(Bound, Cancellation));
            await sending.WaitAsync(Bound, Cancellation);
            await idle.WaitAsync(Bound, Cancellation);
        }
        finally { release.Set(); }
        Assert.Single(a.Requests);
    }
}
