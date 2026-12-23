#pragma warning disable CS1591
using System.Reflection;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>Stop's ownership (#112, round 13): one stop epoch and one gate at a short list of points, and every
/// notification after its owner's transition. Each table case presses the composer's Stop once from inside one
/// notification the notify-site audit lists. The Mac runs the same cases.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatStopOwnershipTests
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
    private static ScriptedConnector.Reply Reply(Func<JsonObject> reply) => (_, model, _) => Task.FromResult(Completion(reply(), model));
    private static ScriptedConnector.Reply Gated(TaskCompletionSource gate, Func<JsonObject> reply) =>
        async (_, model, ct) => { await gate.Task.WaitAsync(ct); return Completion(reply(), model); };

    private static (Project Project, string Clip1, string Clip2) Clips()
    {
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        return (ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>())),
            clips["clip1"]!.GetValue<string>(), clips["clip2"]!.GetValue<string>());
    }

    private static AgentRequest Ask(string text, string clip) => new(text, [], AgentAim.Clip(clip));

    private static async Task UntilAsync(string what, Func<bool> condition)
    {
        var deadline = DateTime.UtcNow + Bound;
        while (!condition() && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.True(condition(), $"Timed out waiting for {what}");
    }

    private static T Field<T>(AgentChatSession session, string name) =>
        (T)typeof(AgentChatSession).GetField(name, BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(session)!;

    private static int ApprovalStopped(AgentChatSession session) => Field<System.Collections.ICollection>(session, "approvalStoppedRuns").Count;

    private static bool Resumable(AgentChatSession session) =>
        Field<System.Collections.ICollection>(session, "resumableRuns").Count > 0;

    private static string[][] Refused(AgentChatSession session) =>
        session.TakeRefusedRequests().Select(item => new[] { item.Request.Text, item.Reason }).ToArray();

    private static AgentTurn? Row(AgentChatSession session, string text) =>
        session.Project.AgentThread?.Turns.FirstOrDefault(turn => turn.Request.Text == text);

    /// <summary>What every case holds once the chat settles: no approval stop registered, no phantom queue entry (Run on is
    /// offered only over a row the creator can see), and the chat idle with its agent unpinned.</summary>
    private static void AssertSettled(AgentChatSession session)
    {
        Assert.Equal(0, ApprovalStopped(session));
        Assert.True(!session.NeedsResume || session.QueuedRequests.Count > 0, "Run on is offered over no row");
        Assert.False(session.IsBusy);
        Assert.Null(session.Binding);
        Assert.DoesNotContain(session.Project.AgentThread?.Turns ?? [], turn => turn.State == AgentTurnState.Running);
    }

    /// <summary>r16: StopPausedSave and EndAnsweringSave went with the paused question (#114: a question ends its turn).</summary>
    public enum NotifySite { AnswerAccepted, AdmissionSave, SteerConversionSave, ApprovalStopSave, Resume, RunOn, SendQueuedRowSave }

    public static TheoryData<NotifySite> Sites => [.. Enum.GetValues<NotifySite>()];

    /// <summary>The notify-site table (#112): the composer's Stop, pressed once from inside each notification. Nothing reaches
    /// the connector after it, no approval stop registers, no phantom queue entry is left, nothing is lost (a request
    /// that hadn't started is a held row, any other input is in the quote), and the chat ends idle and unlocked.</summary>
    [Theory]
    [MemberData(nameof(Sites))]
    public async Task AStopFromEveryNotifySiteStartsNothingAndLosesNothing(NotifySite site)
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        ScriptedConnector.Reply[] script = site switch
        {
            NotifySite.AnswerAccepted => [Reply(Asking), Reply(Done), Reply(Done)],
            NotifySite.AdmissionSave => [Reply(Done)],
            NotifySite.SteerConversionSave => [Gated(release, Done), Reply(Done), Reply(Done)],
            NotifySite.ApprovalStopSave => [Gated(release, Reading), Reply(Done)],
            NotifySite.Resume => [Reply(Reading), Reply(Done)],
            _ => [Gated(release, Done), Reply(Done)],
        };
        var a = new ScriptedConnector(script)
        {
            StatusProbe = async (_, ct) =>
            {
                // A check is asynchronous, as a real one is, so each notification below lands where the table says.
                await Task.Yield();
                // In this case the second check (the follower's) waits until the test has stopped it, so the notification the
                // case names lands while it is still checking.
                if (Interlocked.Increment(ref checks) == 2 && site is NotifySite.RunOn)
                    await checking.Task.WaitAsync(ct);
                return new ConnectorStatus.Ready();
            },
        };
        var budget = site switch { NotifySite.SteerConversionSave or NotifySite.Resume => 1, NotifySite.ApprovalStopSave => 2, _ => 8 };
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture", stepBudget: budget);
        var stops = 0;
        var armed = false;
        void StopOnce()
        {
            if (Interlocked.Exchange(ref stops, 1) == 0) session.Stop();
        }

        switch (site)
        {
            case NotifySite.AnswerAccepted:
            {
                Assert.Null(await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation));
                var question = Assert.Single(session.OpenQuestions);
                // r16: an answer is an ordinary request (#114). Stopped during its check, it is a held row that keeps its
                // question: the card stays open and the answer waits behind Run on.
                Assert.Null(await session.SendAsync(Ask("Crisp", clip1), Cancellation, onAccepted: StopOnce, answering: question.Turn).WaitAsync(Bound, Cancellation));
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                Assert.Single(a.Requests);
                Assert.Equal(question.Turn, Assert.Single(session.OpenQuestions).Turn);
                Assert.True(session.IsAnswerWaiting(question.Turn));
                Assert.Equal(["Crisp"], session.QueuedRequests.Select(item => item.Request.Text));
                Assert.True(session.NeedsResume);
                Assert.Empty(Refused(session));
                break;
            }
            case NotifySite.AdmissionSave:
                session.OnChange = () => { if (Row(session, "Tighten clip one")?.State == AgentTurnState.Running) StopOnce(); };
                await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                // Started means admitted: its row ends stopped, and its request comes back in the quote (R4).
                Assert.Empty(a.Requests);
                Assert.Equal(AgentTurnState.Stopped, Row(session, "Tighten clip one")?.State);
                Assert.Equal([["Tighten clip one", AgentChatSession.StoppedBeforeSentReason]], Refused(session));
                break;
            case NotifySite.SteerConversionSave:
            {
                session.OnChange = () => { if (Row(session, "Keep the music low")?.State == AgentTurnState.Queued) StopOnce(); };
                var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
                await UntilAsync("the request", () => a.Requests.Count == 1);
                Assert.Null(await session.SteerAsync(Ask("Keep the music low", clip1), Cancellation));
                Assert.Null(await session.SteerAsync(Ask("And trim the pause", clip1), Cancellation));
                release.SetResult();
                await running.WaitAsync(Bound, Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                // Both steers were saved in one critical section before the notification, so both stay held rows (R5).
                Assert.Single(a.Requests);
                Assert.Equal(["And trim the pause", "Keep the music low"], session.QueuedRequests.Select(item => item.Request.Text).Order());
                Assert.True(session.NeedsResume);
                Assert.Empty(Refused(session));
                break;
            }
            case NotifySite.ApprovalStopSave:
            {
                // The step boundary's check finds key billing: the turn stops for approval, and Stop lands in that save (G9).
                session.OnChange = () => { if (Row(session, "Tighten clip one")?.State == AgentTurnState.Stopped) StopOnce(); };
                var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
                await UntilAsync("the request", () => a.Requests.Count == 1);
                a.AuthMethod = "api_key";
                release.SetResult();
                await running.WaitAsync(Bound, Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                Assert.Single(a.Requests);
                Assert.Null(session.ApprovalBanner);
                // Continue survives: it is the creator's own later action (CW14).
                Assert.True(Resumable(session));
                break;
            }
            case NotifySite.Resume:
                await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                session.OnChange = () => { if (Volatile.Read(ref armed)) StopOnce(); };
                Volatile.Write(ref armed, true);
                await session.ResumeAsync(ct: Cancellation).WaitAsync(Bound, Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                Assert.Single(a.Requests);
                break;
            case NotifySite.RunOn:
            {
                var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
                await UntilAsync("the request", () => a.Requests.Count == 1);
                Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));
                session.Stop();
                release.SetResult();
                await running.WaitAsync(Bound, Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                session.OnChange = () => { if (Volatile.Read(ref armed)) StopOnce(); };
                Volatile.Write(ref armed, true);
                Assert.Null(session.ResumeQueued());
                await UntilAsync("the settle", () => !session.IsBusy);
                Assert.Single(a.Requests);
                Assert.Equal(["Then trim clip one"], session.QueuedRequests.Select(item => item.Request.Text));
                Assert.True(session.NeedsResume);
                break;
            }
            case NotifySite.SendQueuedRowSave:
            {
                session.OnChange = () => { if (Row(session, "Then trim clip one")?.State == AgentTurnState.Queued) StopOnce(); };
                var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
                await UntilAsync("the request", () => a.Requests.Count == 1);
                Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));
                release.SetResult();
                await running.WaitAsync(Bound, Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
                Assert.Single(a.Requests);
                Assert.Equal(["Then trim clip one"], session.QueuedRequests.Select(item => item.Request.Text));
                Assert.True(session.NeedsResume);
                break;
            }
        }
        Assert.Equal(1, Volatile.Read(ref stops));
        AssertSettled(session);
    }

    /// <summary>A row Stop is the run's own flag, never the epoch (CM4): from the terminal save of a turn with a steer waiting,
    /// or of one asking a question, it ends that turn, hands the steer back, and frees its slot for the next request.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ARowStopFromTheTerminalSaveStopsOnlyThatTurn(bool asks)
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Gated(release, asks ? Asking : Done), Reply(Done)]);
        var (project, clip1, clip2) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture", stepBudget: 1);
        var stops = 0;
        session.OnChange = () =>
        {
            if (Row(session, "Tighten clip one") is not { } row) return;
            var ended = row.State is not (AgentTurnState.Running or AgentTurnState.Queued);
            if ((ended || asks && row.Summary.Contains("Which tone?", StringComparison.Ordinal)) && Interlocked.Exchange(ref stops, 1) == 0)
                session.Stop(row.Id);
        };
        var running = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await UntilAsync("the request", () => a.Requests.Count == 1);
        Assert.Null(await session.SteerAsync(Ask("Keep the music low", clip1), Cancellation));
        Assert.Null(await session.SendAsync(Ask("Cut clip two", clip2), Cancellation));
        await UntilAsync("the other clip's request", () => a.Requests.Count == 2);
        release.SetResult();
        await running.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(1, stops);
        Assert.Equal([["Keep the music low", AgentChatSession.StoppedBeforeSentReason]], Refused(session));
        // The other clip's request still ran: a row Stop holds nothing.
        Assert.Equal(2, a.Requests.Count);
        AssertSettled(session);
    }

    /// <summary>G8: a check restarted from the held row's notification keeps its own cancellation source, so a second Stop
    /// still reaches it and the chat settles.</summary>
    [Fact]
    public async Task ARestartedCheckKeepsItsCancellationSource()
    {
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var a = new ScriptedConnector([Reply(Done)])
        {
            StatusProbe = async (_, ct) =>
            {
                if (Interlocked.Increment(ref checks) == 1) await first.Task;
                else await Task.Delay(Timeout.Infinite, ct);
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var resumed = 0;
        session.OnChange = () =>
        {
            if (Row(session, "Tighten clip one")?.State == AgentTurnState.Queued && Interlocked.Exchange(ref resumed, 1) == 0)
                session.ResumeQueued();
        };
        var sending = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await UntilAsync("the first check", () => Volatile.Read(ref checks) >= 1);
        session.Stop();
        first.SetResult();
        await UntilAsync("the restarted check", () => Volatile.Read(ref checks) >= 2);
        session.Stop();
        await UntilAsync("the chat to settle", () => !session.IsBusy);
        await sending.WaitAsync(Bound, Cancellation);
        Assert.Empty(a.Requests);
        Assert.Equal(["Tighten clip one"], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.NeedsResume);
    }

    /// <summary>G13: Stop at acceptance in a chat too full to save the request's queued row. It comes back in the quote with
    /// the stopped-before-sent reason, as any request Stop caught.</summary>
    [Fact]
    public async Task AStopAtAcceptanceInAFullChatHandsTheRequestBackAsStopped()
    {
        var (project, clip1, _) = Clips();
        var thread = project.AgentThread ?? new AgentThread($"agent-{project.Id}", AgentMode.Propose, []);
        var earlier = Enumerable.Range(0, 200).Select(index => new AgentTurn($"earlier-{index}", AgentTurnKind.Agent,
            DateTimeOffset.FromUnixTimeSeconds(1_795_790_000), new AgentRequest($"Earlier {index}", []), "claude-code", "fixture", "", [],
            AgentTurnState.Pending, [], [], []));
        project = project with { AgentThread = thread with { Turns = [.. thread.Turns, .. earlier] } };
        var a = new ScriptedConnector([Reply(Done)]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        Assert.Null(await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation, onAccepted: session.Stop).WaitAsync(Bound, Cancellation));
        await UntilAsync("the settle", () => !session.IsBusy);
        Assert.Equal([["Tighten clip one", AgentChatSession.StoppedBeforeSentReason]], Refused(session));
        Assert.Empty(a.Requests);
    }

    /// <summary>SM6: Run on pressed while a check Stop caught is still unwinding. That request runs once, nothing is dropped,
    /// and no second Run on is needed.</summary>
    [Fact]
    public async Task ARunOnDuringAStopCaughtCheckStartsItOnceWithoutASecondRunOn()
    {
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var a = new ScriptedConnector([Reply(Done), Reply(Done)])
        {
            StatusProbe = async (_, _) =>
            {
                if (Interlocked.Increment(ref checks) == 1) await checking.Task;
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var sending = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await UntilAsync("the first check", () => Volatile.Read(ref checks) >= 1);
        Assert.Null(await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation));
        session.Stop();
        Assert.True(session.NeedsResume);
        Assert.Null(session.ResumeQueued());
        checking.SetResult();
        await sending.WaitAsync(Bound, Cancellation);
        await UntilAsync("both requests", () => a.Requests.Count == 2);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.False(session.NeedsResume);
        Assert.Empty(session.QueuedRequests);
        Assert.Empty(session.TakeRefusedRequests());
    }

    /// <summary>R11: Run on is offered only over a row the creator can remove. Removing the last one ends the hold, and a
    /// Continue held behind it is dropped, as Stop drops one: its turn stays stopped and never reaches the connector. (A
    /// Continue can be held only while nothing runs, when Stop is a no-op, so this is how a held Continue ends; CW5.)</summary>
    [Fact]
    public async Task RemovingTheLastRowEndsTheHoldAndDropsAHeldContinue()
    {
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Gated(first, Reading), Reply(Done), Reply(Done)]);
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture", stepBudget: 1);
        var tighten = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await UntilAsync("the first request", () => a.Requests.Count == 1);
        // Key billing: the request queued behind it waits for approval, and Not Now holds it behind Run on.
        a.AuthMethod = "api_key";
        await session.SendAsync(Ask("Then trim clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        first.SetResult();
        await tighten.WaitAsync(Bound, Cancellation);
        await UntilAsync("the approval banner", () => session.ApprovalBanner is not null);
        Assert.Null(await session.RespondAsync(session.ApprovalBanner!, false, Cancellation));
        Assert.True(session.OffersContinue);
        await session.ResumeAsync(ct: Cancellation).WaitAsync(Bound, Cancellation);
        Assert.False(session.OffersContinue);
        Assert.True(session.NeedsResume);
        var row = session.QueuedRequests.Single(item => item.Request.Text == "Then trim clip one");
        Assert.True(session.RemoveQueued(row.Id));
        Assert.False(session.NeedsResume);
        Assert.False(session.IsBusy);
        a.AuthMethod = "plan";
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Single(a.Requests);
        Assert.Equal(AgentTurnState.Stopped, Row(session, "Tighten clip one")?.State);
    }

    /// <summary>G9, the second timing: Stop one tick after a turn stopped for approval, while another clip keeps the chat busy.
    /// A later Allow revives neither. Continue is offered for the approval-stopped turn until the creator sends something
    /// new.</summary>
    [Fact]
    public async Task AStopAfterAnApprovalStopKeepsAllowFromRevivingIt()
    {
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var other = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var a = new ScriptedConnector([Gated(first, Reading), Gated(other, Done), Reply(Done), Reply(Done)]);
        var (project, clip1, clip2) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture", stepBudget: 2);
        var tighten = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        await UntilAsync("the first request", () => a.Requests.Count == 1);
        var busy = session.SendAsync(Ask("Cut clip two", clip2), Cancellation);
        await UntilAsync("the other clip's request", () => a.Requests.Count == 2);
        a.AuthMethod = "api_key";
        first.SetResult();
        await tighten.WaitAsync(Bound, Cancellation);
        await UntilAsync("the approval stop", () => ApprovalStopped(session) == 1);
        session.Stop();
        other.SetResult();
        await busy.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(0, ApprovalStopped(session));
        Assert.True(session.OffersContinue);

        // A later request asks for approval; Allow runs it and nothing from before the Stop.
        Assert.Null(await session.SendAsync(Ask("Trim clip two", clip2), Cancellation).WaitAsync(Bound, Cancellation));
        await UntilAsync("the approval banner", () => session.ApprovalBanner is not null);
        Assert.Null(await session.RespondAsync(session.ApprovalBanner!, true, Cancellation).WaitAsync(Bound, Cancellation));
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(3, a.Requests.Count);
        // The creator moved past the stopped turn: Continue is gone, and takes nothing.
        Assert.False(session.OffersContinue);
        await session.ResumeAsync(ct: Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(3, a.Requests.Count);
    }

    /// <summary>G10: an approval hold and a Stop hold at once. A row's Allow for the held binding releases the approval only;
    /// what Stop held waits for Run on.</summary>
    [Fact]
    public async Task ARowAllowDuringAStopHoldRunsNothingStopHeld()
    {
        var firstCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var a = new ScriptedConnector([Reply(Done), Reply(Done)], authMethod: "api_key")
        {
            StatusProbe = async (_, _) =>
            {
                if (Interlocked.Increment(ref checks) == 1) await firstCheck.Task;
                else await secondCheck.Task;
                return new ConnectorStatus.Ready();
            },
        };
        var (project, clip1, clip2) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        var one = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        var two = session.SendAsync(Ask("Cut clip two", clip2), Cancellation);
        await UntilAsync("both checks", () => Volatile.Read(ref checks) >= 2);
        firstCheck.SetResult();
        await UntilAsync("the approval hold", () => session.NeededApproval is not null);
        session.Stop();
        secondCheck.SetResult();
        await Task.WhenAll(one, two).WaitAsync(Bound, Cancellation);
        await UntilAsync("the settle", () => !session.IsBusy && session.QueuedRequests.Count == 2);
        var approval = Assert.IsType<AgentChatApproval>(session.ApprovalBanner);
        var binding = new AgentChatBinding(ConnectorId.ClaudeCode, "fixture");
        Assert.Equal(approval.BindingKey, binding.Key);

        Assert.Null(session.Allow(binding));
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.True(session.IsApproved(binding));
        Assert.Null(session.ApprovalBanner);
        Assert.Empty(a.Requests);
        Assert.True(session.NeedsResume);
        Assert.Equal(2, session.QueuedRequests.Count);
    }

    /// <summary>CW3 with R1: the thread is held for X, the picker moved to Y, and X's row is allowed. The hold ends as Not Now
    /// ends it, the reason comes back for the row, X's own key is approved for its price, and nothing is stranded.</summary>
    [Fact]
    public async Task ARowAllowAfterTheAgentChangedEndsTheHoldAndApprovesItsOwnKey()
    {
        var a = new ScriptedConnector([Reply(Done)], authMethod: "api_key");
        var b = new ScriptedConnector([Reply(Done)], ConnectorId.Codex);
        var x = new AgentChatBinding(a.Id, "model-a");
        var y = new AgentChatBinding(b.Id, "model-b");
        AgentChatProvision current = new AgentChatProvision.Bound(x, a);
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, () => current);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        await UntilAsync("the approval banner", () => session.ApprovalBanner is not null);
        Assert.Equal(x.Key, session.ApprovalBanner!.BindingKey);
        current = new AgentChatProvision.Bound(y, b);

        Assert.Equal(AgentChatSession.AgentChangedReason, session.Allow(x));
        Assert.Null(session.ApprovalBanner);
        Assert.Null(session.NeededApproval);
        Assert.True(session.IsApproved(x));
        Assert.True(session.NeedsResume);
        Assert.Equal(["Tighten clip one"], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.Null(session.ResumeQueued(y.Key));
        await UntilAsync("the request on Y", () => b.Requests.Count == 1);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Empty(a.Requests);
    }

    /// <summary>CW14: Continue survives a Stop that lands in the terminal save of a turn that ran out of steps.</summary>
    [Fact]
    public async Task AContinueSurvivesAStopInTheTerminalSave()
    {
        var a = new ScriptedConnector([Reply(Reading), Reply(Done)]);
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture", stepBudget: 1);
        var stops = 0;
        session.OnChange = () =>
        {
            if (Row(session, "Tighten clip one") is { State: not (AgentTurnState.Running or AgentTurnState.Queued) } &&
                Interlocked.Exchange(ref stops, 1) == 0)
                session.Stop();
        };
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(1, stops);
        Assert.True(Resumable(session));
        await session.ResumeAsync(ct: Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(2, a.Requests.Count);
    }

    public static TheoryData<string> CancelOrders => ["stop-then-cancel", "cancel-then-stop", "cancel-stop-resume"];

    /// <summary>A caller's cancellation during the check wins over Stop, in either order, so Run on sends nothing.</summary>
    [Theory]
    [MemberData(nameof(CancelOrders))]
    public async Task CallerCancellationDuringPreflightBeatsStop(string order)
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
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, a, "fixture");
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(Cancellation);
        var sending = session.SendAsync(Ask("Tighten clip one", clip1), cts.Token);
        await entered.Task.WaitAsync(Bound, Cancellation);
        if (order == "stop-then-cancel")
        {
            session.Stop();
            cts.Cancel();
        }
        else
        {
            cts.Cancel();
            session.Stop();
            if (order == "cancel-stop-resume") session.ResumeQueued();
        }
        release.TrySetResult();
        await sending.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.False(session.NeedsResume);
        Assert.Empty(session.QueuedRequests);
        Assert.DoesNotContain(session.Project.AgentThread?.Turns ?? [], turn => turn.State == AgentTurnState.Queued && turn.Request.Text == "Tighten clip one");
        var quoted = session.TakeRefusedRequests();
        Assert.Equal(AgentChatSession.StoppedBeforeSentReason, Assert.Single(quoted).Reason);
        Assert.Equal("Tighten clip one", quoted[0].Request.Text);
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Empty(a.Requests);
    }

    /// <summary>KK10: a write hold before the first send requeues the row and never publishes it stopped.</summary>
    [Fact]
    public async Task AWriteHoldBeforeTheFirstSendNeverPublishesStopped()
    {
        var connector = new ScriptedConnector([new JsonObject { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true }]);
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var sawStopped = false;
        var paused = false;
        session.OnChange = () =>
        {
            var turn = session.Project.AgentThread?.Turns.FirstOrDefault(item => item.Request.Text == "Brighten this");
            if (turn?.State == AgentTurnState.Running && !paused)
            {
                paused = true;
                session.PauseForUnwritable();
            }
            if (turn?.State == AgentTurnState.Stopped) sawStopped = true;
        };
        await session.SendAsync(new AgentRequest("Brighten this", [], AgentAim.Clip(clip1)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.False(sawStopped);
        Assert.Contains(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Brighten this" && turn.State == AgentTurnState.Queued);
        Assert.Empty(connector.Requests);
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Single(connector.Requests);
    }

    /// <summary>REGRESSIONS1: an answer admitted, then held before it goes out, still carries its question when Run on sends it.</summary>
    [Fact]
    public async Task AHeldAnswerKeepsItsQuestion()
    {
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var done = new JsonObject { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true };
        var connector = new ScriptedConnector([asking, done, done]);
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        Assert.Null(await session.SendAsync(new AgentRequest("Tighten the opening.", [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(Bound, Cancellation));
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        var card = Assert.Single(session.OpenQuestions);
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.Any(turn => turn.State == AgentTurnState.Running && turn.Request.Text == "Crisp") == true)
                session.WriteReason = () => "Missing";
        };
        Assert.Null(await session.SendAsync(new AgentRequest("Crisp", [], AgentAim.Clip(clip1)), Cancellation, answering: card.Turn).WaitAsync(Bound, Cancellation));
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Single(connector.Requests);
        session.OnChange = null;
        session.WriteReason = null;
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Empty(session.OpenQuestions);
    }

    /// <summary>REGRESSIONS1: a queued row's bought receipt and offer survive admit-then-hold.</summary>
    [Fact]
    public async Task AHeldQueuedRowKeepsItsReceiptAndOffer()
    {
        var (project, clip1, _) = Clips();
        var when = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var receipt = new AgentEvent(AgentEventKind.Bought, "Score $2.00", "Score", when);
        var offer = new AgentOffer("offer-score", AgentOfferKind.GenerateMusic, "Score", "2.00", AgentOfferState.Offered);
        var queued = new AgentTurn("q-bought", AgentTurnKind.Agent, when, new AgentRequest("Keep the invented score.", [], AgentAim.Clip(clip1)),
            "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [offer], [receipt]);
        var session = new AgentChatSession(project with { AgentThread = new AgentThread("loaded", AgentMode.Propose, [queued]) },
            FixtureLoader.SharedRoot, new ScriptedConnector([new JsonObject { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true }]), "fixture");
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.Any(turn => turn.Id == "q-bought" && turn.State == AgentTurnState.Running) == true)
                session.WriteReason = () => "Missing";
        };
        Assert.Null(session.ResumeQueued());
        var deadline = DateTime.UtcNow + Bound;
        AgentTurn? row = null;
        while (row is null && DateTime.UtcNow < deadline)
        {
            if (!session.IsBusy && session.WriteReason is not null)
                row = session.Project.AgentThread?.Turns.FirstOrDefault(turn => turn.Request.Text == "Keep the invented score." && turn.State == AgentTurnState.Queued);
            if (row is null) await Task.Delay(5, Cancellation);
        }
        Assert.NotNull(row);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        session.WriteReason = null;
        row = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Keep the invented score.");
        Assert.Equal(AgentTurnState.Queued, row.State);
        Assert.Contains(receipt, row.Events);
        Assert.Equal(offer, Assert.Single(row.Offers));
    }

    /// <summary>Clip one's request fails or runs out of steps, clip two's always runs out of steps and then finishes.</summary>
    private static (AgentChatSession Session, Func<string, int> Sent, string Clip1, string Clip2) StepLimited(bool firstFails, Func<string, Task>? hold = null)
    {
        var sent = new Dictionary<string, int>(StringComparer.Ordinal);
        int Sent(string text) { lock (sent) return sent.GetValueOrDefault(text); }
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, _) =>
        {
            var text = request.Instruction.Split("CURRENT USER MESSAGE AND CONTEXT (data)\n")[1].Split('\n')[0]
                .Contains("Tighten clip one", StringComparison.Ordinal) ? "Tighten clip one" : "Trim clip two";
            int call;
            lock (sent) sent[text] = call = sent.GetValueOrDefault(text) + 1;
            if (call == 1 && hold is not null) await hold(text);
            if (call == 1 && firstFails && text == "Tighten clip one") throw new InvalidOperationException("The agent dropped the connection.");
            return Completion(call == 1 ? Reading() : Done(), model);
        });
        var (project, clip1, clip2) = Clips();
        return (new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1), Sent, clip1, clip2);
    }

    /// <summary>Continue resumes only the work it is offered for: a turn the creator left behind, failed or out of steps, never
    /// goes out again with a later turn's Continue.</summary>
    [Theory, InlineData(true), InlineData(false)]
    public async Task ContinueLeavesAnEarlierTurnTheCreatorMovedPast(bool firstFails)
    {
        var (session, sent, clip1, clip2) = StepLimited(firstFails);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.SendAsync(Ask("Trim clip two", clip2), Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        await session.ResumeAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal((1, 2), (sent("Tighten clip one"), sent("Trim clip two")));
    }

    /// <summary>Continue shown for a write-held turn takes that turn alone: a later turn that failed after it went out, or ran out
    /// of steps, stays where the creator left it once something else finished.</summary>
    [Theory, InlineData(true), InlineData(false)]
    public async Task ContinueForAHeldTurnTakesNoTurnTheCreatorMovedPast(bool laterFails)
    {
        var sent = new List<string>();
        int Sent(string text) { lock (sent) return sent.Count(item => item == text); }
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            var message = request.Instruction.Split("CURRENT USER MESSAGE AND CONTEXT (data)\n")[1].Split('\n')[0];
            var text = new[] { "Hold clip one", "Tighten clip two", "Finish clip two" }.Single(item => message.Contains(item, StringComparison.Ordinal));
            lock (sent) sent.Add(text);
            if (text == "Tighten clip two" && laterFails) throw new InvalidOperationException("The agent dropped the connection.");
            return Task.FromResult(Completion(text != "Finish clip two" && Sent(text) == 1 ? Reading() : Done(), model));
        });
        var (project, clip1, clip2) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        async Task IdleAsync(Task work)
        {
            await work.WaitAsync(TimeSpan.FromSeconds(60), Cancellation);
            await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(60), Cancellation);
        }
        await IdleAsync(session.SendAsync(Ask("Hold clip one", clip1), Cancellation));
        session.WriteReason = () => "Missing";
        await IdleAsync(session.ResumeAsync(Cancellation));
        session.WriteReason = null;
        await IdleAsync(session.SendAsync(Ask("Tighten clip two", clip2), Cancellation));
        await IdleAsync(session.SendAsync(Ask("Finish clip two", clip2), Cancellation));
        Assert.True(session.OffersContinue);
        await IdleAsync(session.ResumeAsync(Cancellation));
        Assert.Equal((2, 1, 1), (Sent("Hold clip one"), Sent("Tighten clip two"), Sent("Finish clip two")));
        Assert.False(session.OffersContinue);
        await IdleAsync(session.ResumeAsync(Cancellation));
        Assert.Equal((2, 1, 1), (Sent("Hold clip one"), Sent("Tighten clip two"), Sent("Finish clip two")));
    }

    /// <summary>A failed turn leaves Continue the moment its Try Again is accepted, so nothing is left to send it a third time.</summary>
    [Fact]
    public async Task AnAcceptedTryAgainTakesTheFailedTurnOffContinue()
    {
        var (session, sent, clip1, _) = StepLimited(firstFails: true);
        await session.SendAsync(Ask("Tighten clip one", clip1), Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.True(Resumable(session));
        var failed = Assert.IsType<AgentRequest>(session.FailedRequest);
        var left = false;
        Assert.Null(await session.SubmitAsync(failed with { Acceptance = null }, Cancellation, onAccepted: () => left = !Resumable(session), retries: failed)
            .WaitAsync(Bound, Cancellation));
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.True(left);
        await session.ResumeAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(2, sent("Tighten clip one"));
    }

    /// <summary>Two turns side by side: both out of steps continue together, and one that failed stays with Try Again.</summary>
    [Theory, InlineData(true), InlineData(false)]
    public async Task ContinueResumesEveryTurnThatRanOutTogether(bool firstFails)
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var (session, sent, clip1, clip2) = StepLimited(firstFails, text => (text == "Trim clip two" ? releaseSecond : release).Task.WaitAsync(Bound));
        var first = session.SendAsync(Ask("Tighten clip one", clip1), Cancellation);
        var second = session.SendAsync(Ask("Trim clip two", clip2), Cancellation);
        await UntilAsync("both requests", () => sent("Tighten clip one") == 1 && sent("Trim clip two") == 1);
        release.SetResult();
        await UntilAsync("the first turn's end", () => Row(session, "Tighten clip one")?.State is AgentTurnState.Failed or AgentTurnState.Stopped
            && session.RunningTurns.Count == 1);
        releaseSecond.SetResult();
        await Task.WhenAll(first, second).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.ResumeAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal((firstFails ? 1 : 2, 2), (sent("Tighten clip one"), sent("Trim clip two")));
    }

    /// <summary>ACCEPTANCE2: a resume the editor rejects never publishes a running row, and one it accepts then sends.</summary>
    [Fact]
    public async Task ARejectedResumeNeverPublishesRunning()
    {
        var steps = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
        {
            var first = Interlocked.Increment(ref steps) == 1;
            var body = new JsonObject { ["say"] = first ? "Reading." : "Done.", ["calls"] = new JsonArray(), ["done"] = !first };
            return Task.FromResult(new RawCompletion(null, body, model, new StopKind.Complete(), null, null));
        });
        var (project, clip1, _) = Clips();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        Assert.Null(await session.SendAsync(new AgentRequest("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(Bound, Cancellation));
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        var turnId = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten clip one").Id;
        var sawRunning = false;
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.Any(turn => turn.Id == turnId && turn.State == AgentTurnState.Running) == true)
                sawRunning = true;
        };
        session.AcceptResume = candidate =>
        {
            if (session.Project.AgentThread?.Turns.Any(turn => turn.Id == turnId && turn.State == AgentTurnState.Running) == true)
                sawRunning = true;
            return null;
        };
        await session.ResumeAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.False(sawRunning);
        Assert.NotEqual(AgentTurnState.Running, session.Project.AgentThread!.Turns.Single(turn => turn.Id == turnId).State);
        session.AcceptResume = candidate => candidate;
        await session.ResumeAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(2, connector.Requests.Count);
    }
}
