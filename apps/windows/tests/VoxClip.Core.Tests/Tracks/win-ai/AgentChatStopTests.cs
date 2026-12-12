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

    [Fact]
    public async Task OneStopEndsAnOpenQuestionToo()
    {
        var a = new ScriptedConnector([Asking()]);
        var (project, clip1) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Single(session.OpenQuestions);
        Assert.True(session.IsBusy);

        session.Stop();
        Assert.Empty(session.OpenQuestions);
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns[0].State);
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
}
