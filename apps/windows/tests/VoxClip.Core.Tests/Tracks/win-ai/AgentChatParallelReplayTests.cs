#pragma warning disable CS1591
using System.Globalization;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatParallelReplayTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;
    private static string CurrentMessage(string instruction)
    {
        const string marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n";
        var start = instruction.IndexOf(marker, StringComparison.Ordinal);
        if (start < 0) return instruction;
        start += marker.Length;
        var end = instruction.IndexOf('\n', start);
        return end < 0 ? instruction[start..] : instruction[start..end];
    }

    private static decimal Usd(string value) => decimal.Parse(value, CultureInfo.InvariantCulture);

    private static JsonObject Reply(string say, bool done = true, JsonNode?[]? calls = null, JsonNode? question = null)
    {
        var result = new JsonObject
        {
            ["say"] = say,
            ["calls"] = new JsonArray((calls ?? []).Select(c => c?.DeepClone()).ToArray()),
            ["done"] = done,
        };
        if (question is not null) result["question"] = question.DeepClone();
        return result;
    }

    private sealed class BarrierState
    {
        private readonly object gate = new();
        private readonly Dictionary<string, int> activePerClip = new(StringComparer.Ordinal);
        private readonly Dictionary<string, int> maxPerClip = new(StringComparer.Ordinal);
        private int active;
        private int maxActive;

        public int Enter(string key)
        {
            lock (gate)
            {
                active++;
                if (active > maxActive) maxActive = active;
                var next = activePerClip.GetValueOrDefault(key) + 1;
                activePerClip[key] = next;
                if (next > maxPerClip.GetValueOrDefault(key)) maxPerClip[key] = next;
                return active;
            }
        }

        public void Leave(string key)
        {
            lock (gate)
            {
                active = Math.Max(0, active - 1);
                activePerClip[key] = Math.Max(0, activePerClip.GetValueOrDefault(key) - 1);
            }
        }

        public int MaxActive { get { lock (gate) return maxActive; } }
        public int MaxForClip(string key) { lock (gate) return maxPerClip.GetValueOrDefault(key); }
    }

    private static async Task WaitUntilAsync(Func<bool> predicate, CancellationToken ct)
    {
        var deadline = DateTimeOffset.UtcNow.AddSeconds(5);
        while (!predicate() && DateTimeOffset.UtcNow < deadline)
            await Task.Delay(10, ct);
    }

    [Fact]
    public async Task TwoClipsRunConcurrentlyWithIndependentRowsAndUndo()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var req1 = two["clip1Request"]!.GetValue<string>();
        var req2 = two["clip2Request"]!.GetValue<string>();
        var reply1 = Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!]);
        var reply2 = Reply(two["clip2Say"]!.GetValue<string>(), true, [two["clip2Proposal"]!]);

        var barrier = new BarrierState();
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var isClip1 = CurrentMessage(request.Instruction).Contains(req1, StringComparison.Ordinal);
            var key = isClip1 ? clip1 : clip2;
            if (barrier.Enter(key) == 2) bothIn.TrySetResult();
            await release.Task.WaitAsync(ct);
            barrier.Leave(key);
            return new RawCompletion(null, (isClip1 ? reply1 : reply2).DeepClone(), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var running = session.SendAsync(new(req1, [], AgentAim.Clip(clip1)), Cancellation);
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        await session.SendAsync(new(req2, [], AgentAim.Clip(clip2)), Cancellation);
        await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(2, session.RunningTurns.Count);
        release.SetResult();
        await running;
        await session.WaitUntilIdleAsync(Cancellation);

        Assert.Equal(2, barrier.MaxActive);
        Assert.Equal(1, barrier.MaxForClip(clip1));
        Assert.Equal(1, barrier.MaxForClip(clip2));

        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(2, turns.Count);
        var t1 = turns.Single(turn => turn.Request.Text == req1);
        var t2 = turns.Single(turn => turn.Request.Text == req2);
        Assert.Equal(AgentTurnState.Pending, t1.State);
        Assert.Equal(AgentTurnState.Pending, t2.State);
        Assert.Single(t1.Changes);
        Assert.Single(t2.Changes);
        Assert.NotNull(t1.Check);
        Assert.NotNull(t2.Check);

        var plan1 = AgentTurns.PlanUndo(session.Project, t1.Id);
        Assert.False(plan1.RequiresConfirmation);
        var afterUndo1 = AgentTurns.Undo(session.Project, plan1);
        Assert.DoesNotContain(afterUndo1.ClipControls, c => c.ClipId == clip1);
        Assert.Contains(afterUndo1.ClipControls, c => c.ClipId == clip2);

        var plan2 = AgentTurns.PlanUndo(afterUndo1, t2.Id);
        Assert.False(plan2.RequiresConfirmation);
        var afterUndo2 = AgentTurns.Undo(afterUndo1, plan2);
        Assert.DoesNotContain(afterUndo2.ClipControls, c => c.ClipId == clip2);
    }

    [Fact]
    public async Task CrossClipProposalIsRefusedWhileOtherClipRuns()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var cross = fixture["crossClipRefusal"]!;
        var req1 = cross["clip1Request"]!.GetValue<string>();
        var req2 = cross["clip2Request"]!.GetValue<string>();
        var expectedRefusal = cross["expectedRefusal"]!.GetValue<string>();
        var badReply = Reply("Trying Clip 2.", false, [cross["badProposal"]!]);
        var fixedReply = Reply("Fixed Clip 1.", true, [cross["fixedProposal"]!]);
        var clip2Reply = Reply("Done Clip 2.", true, [cross["clip2Proposal"]!]);

        var barrier = new BarrierState();
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip1Retried = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip1Attempts = 0;

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            if (CurrentMessage(request.Instruction).Contains(req1, StringComparison.Ordinal))
            {
                var attempt = Interlocked.Increment(ref clip1Attempts);
                if (attempt == 1)
                {
                    if (barrier.Enter(clip1) == 2) bothIn.TrySetResult();
                    await bothIn.Task.WaitAsync(ct);
                    return new RawCompletion(null, badReply.DeepClone(), model, new StopKind.Complete(), null, null);
                }
                Assert.Contains(expectedRefusal, request.Instruction, StringComparison.Ordinal);
                clip1Retried.TrySetResult();
                barrier.Leave(clip1);
                return new RawCompletion(null, fixedReply.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            if (barrier.Enter(clip2) == 2) bothIn.TrySetResult();
            await releaseClip2.Task.WaitAsync(ct);
            barrier.Leave(clip2);
            return new RawCompletion(null, clip2Reply.DeepClone(), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var running = session.SendAsync(new(req1, [], AgentAim.Clip(clip1)), Cancellation);
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        await session.SendAsync(new(req2, [], AgentAim.Clip(clip2)), Cancellation);
        await clip1Retried.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        releaseClip2.SetResult();
        await running;
        await session.WaitUntilIdleAsync(Cancellation);

        var turns = session.Project.AgentThread!.Turns;
        var t1 = turns.Single(turn => turn.Request.Text == req1);
        var t2 = turns.Single(turn => turn.Request.Text == req2);
        Assert.False(t1.Steps[0].Ok);
        Assert.Contains(expectedRefusal, t1.Steps[0].Digest, StringComparison.Ordinal);
        Assert.True(t1.Steps[^1].Ok);
        Assert.All(t2.Steps, step => Assert.True(step.Ok));
        Assert.Equal(1.2, session.Project.ClipControls.Single(c => c.ClipId == clip1).Speed);
        Assert.Contains(session.Project.ClipControls, c => c.ClipId == clip2);
    }

    [Fact]
    public async Task SpendHoldWaitsAtTheCapAndStartsWhenAnotherFinishes()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var spend = fixture["spendHoldAtCap"]!;
        var cap = Usd(spend["capUSD"]!.GetValue<string>());
        var reqs = spend["requests"]!.AsArray().Select(n => n!.AsObject()).ToArray();
        var pool = new AgentSpendPool(cap);

        var barrier = new BarrierState();
        var twoStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseRest = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            foreach (var item in reqs)
            {
                var text = item["text"]!.GetValue<string>();
                if (!CurrentMessage(request.Instruction).Contains(text, StringComparison.Ordinal)) continue;
                var cid = item["clipId"]!.GetValue<string>();
                if (barrier.Enter(cid) == 2) twoStarted.TrySetResult();
                if (cid == clip1) await releaseFirst.Task.WaitAsync(ct);
                else if (cid == clip2) await releaseRest.Task.WaitAsync(ct);
                barrier.Leave(cid);
                return new RawCompletion(null, Reply(item["say"]!.GetValue<string>()), model, new StopKind.Complete(), null, null);
            }
            return new RawCompletion(null, Reply("Done"), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", spendBudget: pool);
        var running = session.SendAsync(new(reqs[0]["text"]!.GetValue<string>(), [], AgentAim.Clip(reqs[0]["clipId"]!.GetValue<string>())),
            Cancellation, spendQuoteUsd: Usd(reqs[0]["quoteUSD"]!.GetValue<string>()));
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        await session.SendAsync(new(reqs[1]["text"]!.GetValue<string>(), [], AgentAim.Clip(reqs[1]["clipId"]!.GetValue<string>())),
            Cancellation, spendQuoteUsd: Usd(reqs[1]["quoteUSD"]!.GetValue<string>()));
        await twoStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.SendAsync(new(reqs[2]["text"]!.GetValue<string>(), [], AgentAim.Clip(reqs[2]["clipId"]!.GetValue<string>())),
            Cancellation, spendQuoteUsd: Usd(reqs[2]["quoteUSD"]!.GetValue<string>()));

        Assert.Equal(2, session.RunningTurns.Count);
        Assert.Equal(0m, pool.Remaining);
        var waiting = Assert.Single(session.QueuedRequests);
        Assert.Equal(reqs[2]["text"]!.GetValue<string>(), waiting.Request.Text);
        var waitCap = Assert.IsType<AgentChatScheduler.QueuePlacement.WaitingForCap>(waiting.Placement);
        Assert.Equal(Usd(spend["expectedShortfallUSD"]!.GetValue<string>()), waitCap.ShortfallUsd);

        releaseFirst.SetResult();
        await WaitUntilAsync(() => session.QueuedRequests.Count == 0, Cancellation);
        releaseRest.SetResult();
        await running;
        await session.WaitUntilIdleAsync(Cancellation);

        Assert.Empty(session.QueuedRequests);
        Assert.Equal(cap, pool.Remaining);
        Assert.Equal(3, session.Project.AgentThread!.Turns.Count);
    }

    [Fact]
    public async Task QuestionPausesOnlyOneClipAndQueuedSkillSurvivesFollowUpQuestion()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/skill-queued-question.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var firstMessage = fixture["firstMessage"]!.GetValue<string>();
        var followUpMessage = fixture["followUpMessage"]!.GetValue<string>();
        var otherClipMessage = fixture["otherClipMessage"]!.GetValue<string>();
        var skillMessage = fixture["skillMessage"]!.GetValue<string>();

        var data = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var library = SkillLibrary.Load(FixtureLoader.SharedRoot, data);
        var skill = Assert.IsType<ResolvedSkill>(Assert.Single(library.Entries, entry => entry.Name == fixture["skillName"]!.GetValue<string>()).Resolved);

        var enteredFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var firstSeen = 0;
        var followUpSeen = 0;

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            if (current.Contains(firstMessage, StringComparison.Ordinal))
            {
                if (Interlocked.Increment(ref firstSeen) == 1)
                {
                    enteredFirst.TrySetResult();
                    await releaseFirst.Task.WaitAsync(ct);
                    return new RawCompletion(null, fixture["firstQuestion"]!.DeepClone(), model, new StopKind.Complete(), null, null);
                }
                return new RawCompletion(null, Reply(fixture["firstFinish"]!.GetValue<string>()), model, new StopKind.Complete(), null, null);
            }
            if (current.Contains(otherClipMessage, StringComparison.Ordinal))
                return new RawCompletion(null, Reply(fixture["otherClipFinish"]!.GetValue<string>()), model, new StopKind.Complete(), null, null);
            if (current.Contains(followUpMessage, StringComparison.Ordinal))
            {
                if (Interlocked.Increment(ref followUpSeen) == 1)
                    return new RawCompletion(null, fixture["followUpQuestion"]!.DeepClone(), model, new StopKind.Complete(), null, null);
                return new RawCompletion(null, Reply(fixture["followUpFinish"]!.GetValue<string>()), model, new StopKind.Complete(), null, null);
            }
            return new RawCompletion(null, Reply(fixture["skillFinish"]!.GetValue<string>()), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var running = session.SendAsync(new(firstMessage, [], AgentAim.Clip(clip1)), Cancellation);
        await enteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.SendAsync(new(followUpMessage, [], AgentAim.Clip(clip1)), Cancellation);
        releaseFirst.SetResult();
        await running;
        await session.WaitUntilIdleAsync(Cancellation);

        Assert.Single(session.OpenQuestions);
        Assert.Equal([followUpMessage], session.QueuedRequests.Select(q => q.Request.Text).ToArray());

        await session.SendAsync(new(skillMessage, [], AgentAim.Clip(clip1), Skill: skill), Cancellation);
        Assert.Single(session.OpenQuestions);
        Assert.Equal([followUpMessage, skillMessage], session.QueuedRequests.Select(q => q.Request.Text).ToArray());

        await session.SendAsync(new(otherClipMessage, [], AgentAim.Clip(clip2)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Contains(session.Project.AgentThread!.Turns, t => t.Request.Text == otherClipMessage && t.State == AgentTurnState.Kept);
        Assert.Single(session.OpenQuestions);

        var q1 = session.OpenQuestions[0];
        await session.AnswerAsync(q1.TurnId, new(fixture["firstAnswer"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Single(session.OpenQuestions);
        Assert.Equal("How tight?", session.OpenQuestions[0].Question.Text);
        Assert.Equal([skillMessage], session.QueuedRequests.Select(q => q.Request.Text).ToArray());

        var q2 = session.OpenQuestions[0];
        await session.AnswerAsync(q2.TurnId, new(fixture["followUpAnswer"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);

        var skillTurn = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(skillMessage, skillTurn.Request.Text);
        Assert.Equal(skill, skillTurn.Request.Skill);
        var instruction = connector.Requests[^1].Instruction;
        Assert.Contains($"The creator's skill for this request: {skill.Name}\n{skill.Text}", instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("The user added while you worked:", instruction, StringComparison.Ordinal);
    }

    [Fact]
    public async Task StoppingOneClipContinuesOtherAndStartsQueuedSameClip()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var barrier = new BarrierState();
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1a = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            if (current.Contains("First on Clip 1", StringComparison.Ordinal))
            {
                if (barrier.Enter(clip1) == 2) bothIn.TrySetResult();
                try { await releaseClip1a.Task.WaitAsync(ct); }
                finally { barrier.Leave(clip1); }
                return new RawCompletion(null, Reply("Never saved"), model, new StopKind.Complete(), null, null);
            }
            if (current.Contains("Second on Clip 1", StringComparison.Ordinal))
            {
                barrier.Enter(clip1);
                barrier.Leave(clip1);
                return new RawCompletion(null, Reply("Second done"), model, new StopKind.Complete(), null, null);
            }
            if (barrier.Enter(clip2) == 2) bothIn.TrySetResult();
            await releaseClip2.Task.WaitAsync(ct);
            barrier.Leave(clip2);
            return new RawCompletion(null, Reply("Clip 2 done"), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var running = session.SendAsync(new("First on Clip 1", [], AgentAim.Clip(clip1)), Cancellation);
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        await session.SendAsync(new("Work on Clip 2", [], AgentAim.Clip(clip2)), Cancellation);
        await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.SendAsync(new("Second on Clip 1", [], AgentAim.Clip(clip1)), Cancellation);
        Assert.Equal(["Second on Clip 1"], session.QueuedRequests.Select(q => q.Request.Text).ToArray());

        var clip1Turn = session.RunningTurns.Single(turn => turn.Scope == new AgentChatScope.Clip(clip1));
        session.Stop(clip1Turn.Id);
        releaseClip1a.TrySetResult();

        await WaitUntilAsync(() => session.QueuedRequests.Count == 0, Cancellation);
        Assert.Contains(session.RunningTurns, turn => turn.Scope == new AgentChatScope.Clip(clip2));
        releaseClip2.SetResult();
        await running;
        await session.WaitUntilIdleAsync(Cancellation);

        Assert.Equal(1, barrier.MaxForClip(clip1));
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(AgentTurnState.Stopped, turns.Single(t => t.Request.Text == "First on Clip 1").State);
        Assert.Equal(AgentTurnState.Kept, turns.Single(t => t.Request.Text == "Second on Clip 1").State);
        Assert.Equal(AgentTurnState.Kept, turns.Single(t => t.Request.Text == "Work on Clip 2").State);
    }

    [Fact]
    public async Task ClaudeModeRunsInParallelAndNeverAsks()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var req1 = two["clip1Request"]!.GetValue<string>();
        var req2 = two["clip2Request"]!.GetValue<string>();
        var question = new JsonObject { ["text"] = "Should I trim?", ["answers"] = new JsonArray("Yes", "No") };
        var barrier = new BarrierState();
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var isClip1 = CurrentMessage(request.Instruction).Contains(req1, StringComparison.Ordinal);
            if (barrier.Enter(isClip1 ? clip1 : clip2) == 2) bothIn.TrySetResult();
            await release.Task.WaitAsync(ct);
            barrier.Leave(isClip1 ? clip1 : clip2);
            var payload = Reply(
                isClip1 ? two["clip1Say"]!.GetValue<string>() : two["clip2Say"]!.GetValue<string>(),
                true,
                [isClip1 ? two["clip1Proposal"]! : two["clip2Proposal"]!],
                question);
            return new RawCompletion(null, payload, model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", defaultMode: AgentMode.Claude);
        var running = session.SendAsync(new(req1, [], AgentAim.Clip(clip1)), Cancellation);
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        await session.SendAsync(new(req2, [], AgentAim.Clip(clip2)), Cancellation);
        await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        release.SetResult();
        await running;
        await session.WaitUntilIdleAsync(Cancellation);

        Assert.Empty(session.OpenQuestions);
        Assert.Equal(2, barrier.MaxActive);
        Assert.All(session.Project.AgentThread!.Turns, t => Assert.Equal(AgentTurnState.Kept, t.State));
    }

    [Fact]
    public async Task ConcurrentWordCutsUndoIndependentlyAndQueuedOverlapConfirms()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var overlap = fixture["overlapUndo"]!;
        var reply1 = Reply("Cut Clip 1 filler.", true, [overlap["clip1Proposal"]!]);
        var reply2 = Reply("Cut Clip 2 filler.", true, [overlap["clip2Proposal"]!]);
        var speed1Reply = Reply("Speed up Clip 1.", true, [fixture["twoClips"]!["clip1Proposal"]!]);
        var speed2Reply = Reply("Speed up Clip 1 more.", true, [new JsonObject
        {
            ["tool"] = "propose_timeline",
            ["args"] = new JsonObject
            {
                ["clipId"] = clip1,
                ["reason"] = "Speed up Clip 1 more.",
                ["speed"] = new JsonObject { ["rate"] = 1.4 }
            }
        }]);
        var barrier = new BarrierState();
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip1CutWordId = overlap["clip1CutWordId"]!.GetValue<string>();
        var clip2CutWordId = overlap["clip2CutWordId"]!.GetValue<string>();
        var expectedRequiresConfirmation = overlap["expectedRequiresConfirmation"]!.GetValue<bool>();
        var expectedKeptCutWordIds = overlap["expectedKeptCutWordIdsAfterUndoClip1"]!.AsArray()
            .Select(node => node!.GetValue<string>()).ToArray();

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            if (current.Contains("Cut Clip 1", StringComparison.Ordinal))
            {
                if (barrier.Enter(clip1) == 2) bothIn.TrySetResult();
                await releaseClip1.Task.WaitAsync(ct);
                barrier.Leave(clip1);
                return new RawCompletion(null, reply1.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            if (current.Contains("Cut Clip 2", StringComparison.Ordinal))
            {
                if (barrier.Enter(clip2) == 2) bothIn.TrySetResult();
                await releaseClip2.Task.WaitAsync(ct);
                barrier.Leave(clip2);
                return new RawCompletion(null, reply2.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            if (current.Contains("Speed 1", StringComparison.Ordinal))
                return new RawCompletion(null, speed1Reply.DeepClone(), model, new StopKind.Complete(), null, null);
            return new RawCompletion(null, speed2Reply.DeepClone(), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var running = session.SendAsync(new("Cut Clip 1", [], AgentAim.Clip(clip1)), Cancellation);
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        var running2 = session.SendAsync(new("Cut Clip 2", [], AgentAim.Clip(clip2)), Cancellation);
        await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        releaseClip1.SetResult();
        await WaitUntilAsync(() => session.Project.Edits.CutWordIds.Contains(clip1CutWordId), Cancellation);
        releaseClip2.SetResult();
        await running;
        await running2;
        await session.WaitUntilIdleAsync(Cancellation);

        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(2, turns.Count);
        Assert.Contains(clip1CutWordId, session.Project.Edits.CutWordIds);
        Assert.Contains(clip2CutWordId, session.Project.Edits.CutWordIds);
        var cut1 = turns.Single(turn => turn.Request.Text == "Cut Clip 1");
        var cutPlan = AgentTurns.PlanUndo(session.Project, cut1.Id);
        Assert.Equal(expectedRequiresConfirmation, cutPlan.RequiresConfirmation);
        var afterCutUndo = AgentTurns.Undo(session.Project, cutPlan, confirmed: expectedRequiresConfirmation);
        Assert.DoesNotContain(clip1CutWordId, afterCutUndo.Edits.CutWordIds);
        foreach (var kept in expectedKeptCutWordIds)
            Assert.Contains(kept, afterCutUndo.Edits.CutWordIds);

        await session.SendAsync(new("Speed 1", [], AgentAim.Clip(clip1)), Cancellation);
        await session.SendAsync(new("Speed 2", [], AgentAim.Clip(clip1)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        var speed1 = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Speed 1");
        var speed2 = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Speed 2");
        var overlapPlan = AgentTurns.PlanUndo(session.Project, speed1.Id);
        Assert.True(overlapPlan.RequiresConfirmation);
        Assert.Equal([speed2.Id], overlapPlan.Dependants.Select(dep => dep.TurnId));
    }

    [Fact]
    public async Task SaveProposalRunsInCommitOrderSoSlowClip1CannotOverwriteClip2()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var reply1 = Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!]);
        var reply2 = Reply(two["clip2Say"]!.GetValue<string>(), true, [two["clip2Proposal"]!]);
        var barrier = new BarrierState();
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            if (current.Contains(two["clip1Request"]!.GetValue<string>(), StringComparison.Ordinal))
            {
                if (barrier.Enter(clip1) == 2) bothIn.TrySetResult();
                await releaseClip1.Task.WaitAsync(ct);
                barrier.Leave(clip1);
                return new RawCompletion(null, reply1.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            if (barrier.Enter(clip2) == 2) bothIn.TrySetResult();
            await releaseClip2.Task.WaitAsync(ct);
            barrier.Leave(clip2);
            return new RawCompletion(null, reply2.DeepClone(), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        Project? persisted = null;
        var clip1InSave = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip2Saved = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var releaseSave1 = new ManualResetEventSlim(false);
        session.SaveProposal = next =>
        {
            var hasClip1 = next.ClipControls.Any(control => control.ClipId == clip1 && control.Speed > 1.0);
            var hasClip2 = next.ClipControls.Any(control => control.ClipId == clip2 && control.ColorGrade is not null);
            if (hasClip1 && !hasClip2)
            {
                clip1InSave.TrySetResult();
                releaseSave1.Wait(TimeSpan.FromSeconds(5));
            }
            Volatile.Write(ref persisted, next);
            if (hasClip2) clip2Saved.TrySetResult();
            return next;
        };

        var running1 = session.SendAsync(new(two["clip1Request"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation);
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        var running2 = session.SendAsync(new(two["clip2Request"]!.GetValue<string>(), [], AgentAim.Clip(clip2)), Cancellation);
        await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        releaseClip1.SetResult();
        await clip1InSave.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        releaseClip2.SetResult();
        await Task.WhenAny(clip2Saved.Task, Task.Delay(250, Cancellation));
        releaseSave1.Set();

        await running1;
        await running2;
        await session.WaitUntilIdleAsync(Cancellation);

        var finalSaved = Volatile.Read(ref persisted);
        Assert.NotNull(finalSaved);
        Assert.Equal(1.2, finalSaved!.ClipControls.Single(control => control.ClipId == clip1).Speed);
        Assert.Equal("softSkin", finalSaved.ClipControls.Single(control => control.ClipId == clip2).ColorGrade!.Preset);
        var savedTurns = finalSaved.AgentThread!.Turns;
        Assert.Single(savedTurns.Single(turn => turn.Request.Text == two["clip1Request"]!.GetValue<string>()).Changes);
        Assert.Single(savedTurns.Single(turn => turn.Request.Text == two["clip2Request"]!.GetValue<string>()).Changes);
    }

    [Fact]
    public async Task StoppingAClipWaitingBehindAnotherClipsSaveNeverSavesItsEdit()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var reply1 = Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!]);
        var reply2 = Reply(two["clip2Say"]!.GetValue<string>(), true, [two["clip2Proposal"]!]);
        var enteredClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var enteredClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip2Replied = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            if (CurrentMessage(request.Instruction).Contains(two["clip1Request"]!.GetValue<string>(), StringComparison.Ordinal))
            {
                enteredClip1.TrySetResult();
                await releaseClip1.Task.WaitAsync(ct);
                return new RawCompletion(null, reply1.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            enteredClip2.TrySetResult();
            await releaseClip2.Task.WaitAsync(ct);
            clip2Replied.TrySetResult();
            return new RawCompletion(null, reply2.DeepClone(), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        Project? persisted = null;
        var clip1InSave = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip2Saved = false;
        using var releaseSave1 = new ManualResetEventSlim(false);
        session.SaveProposal = next =>
        {
            var hasClip2 = next.ClipControls.Any(control => control.ClipId == clip2 && control.ColorGrade is not null);
            if (hasClip2) Volatile.Write(ref clip2Saved, true);
            else
            {
                clip1InSave.TrySetResult();
                releaseSave1.Wait(TimeSpan.FromSeconds(5));
            }
            Volatile.Write(ref persisted, next);
            return next;
        };

        using var stopClip2 = new CancellationTokenSource();
        var running1 = session.SendAsync(new(two["clip1Request"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation);
        await enteredClip1.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.SendAsync(new(two["clip2Request"]!.GetValue<string>(), [], AgentAim.Clip(clip2)), stopClip2.Token);
        await enteredClip2.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        releaseClip1.SetResult();
        await clip1InSave.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        releaseClip2.SetResult();
        await clip2Replied.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await Task.Delay(300, Cancellation); // let Clip 2 reach the save gate behind Clip 1
        stopClip2.Cancel();
        releaseSave1.Set();

        await running1.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.False(Volatile.Read(ref clip2Saved));
        Assert.DoesNotContain(session.Project.ClipControls, control => control.ClipId == clip2 && control.ColorGrade is not null);
        var clip2Turn = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == two["clip2Request"]!.GetValue<string>());
        Assert.Equal(AgentTurnState.Stopped, clip2Turn.State);
        Assert.Empty(clip2Turn.Changes);
    }

    [Fact]
    public async Task CancellingAPreflightWaitingBehindAnotherClipsSaveNeverSavesItForApproval()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var reply1 = Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!]);
        var calls = new List<string>();
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            lock (calls) calls.Add(CurrentMessage(request.Instruction));
            await releaseClip1.Task.WaitAsync(ct);
            return new RawCompletion(null, reply1.DeepClone(), model, new StopKind.Complete(), null, null);
        }) { AuthMethod = "plan" };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var clip1InSave = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var releaseSave1 = new ManualResetEventSlim(false);
        session.SaveProposal = next =>
        {
            clip1InSave.TrySetResult();
            releaseSave1.Wait(TimeSpan.FromSeconds(5));
            return next;
        };

        // Clip 2's preflight waits at the start hook until Clip 1 holds the commit gate in its proposal save.
        var releaseClip2Preflight = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var starts = 0;
        session.BeforeStartAsync = ct => Interlocked.Increment(ref starts) == 2 ? releaseClip2Preflight.Task.WaitAsync(ct) : Task.CompletedTask;

        var running1 = session.SendAsync(new(two["clip1Request"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation);
        using var stopClip2 = new CancellationTokenSource();
        Assert.Null(await session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(clip2)), stopClip2.Token)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation));
        releaseClip1.SetResult();
        await clip1InSave.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        // The CLI switched to a key, so Clip 2's preflight needs spending approval, then waits behind Clip 1's save.
        connector.AuthMethod = "api_key";
        releaseClip2Preflight.SetResult();
        await Task.Delay(300, Cancellation); // let Clip 2 finish its preflight and reach the commit gate
        stopClip2.Cancel();
        releaseSave1.Set();

        await running1.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        lock (calls) Assert.DoesNotContain(calls, call => call.Contains("Tighten clip two", StringComparison.Ordinal));
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten clip two");
        Assert.Empty(session.QueuedRequests);
        Assert.IsNotType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
    }

    [Fact]
    public async Task AFullChatRefusalDuringPreflightStaysWithItsOwnRequest()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        // 199 protected rows: Clip 1's running row still fits, but no request can be saved while it waits.
        var thread = project.AgentThread ?? new AgentThread($"agent-{project.Id}", AgentMode.Propose, []);
        var earlier = Enumerable.Range(0, 199).Select(index => new AgentTurn($"earlier-{index}", AgentTurnKind.Agent,
            DateTimeOffset.FromUnixTimeSeconds(1_795_790_000), new AgentRequest($"Earlier {index}", []), "claude-code", "fixture", "", [],
            AgentTurnState.Pending, [], [], []));
        project = project with { AgentThread = thread with { Turns = [.. thread.Turns, .. earlier] } };
        var enteredFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = new List<string>();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            lock (calls) calls.Add(current);
            if (current.Contains("Tighten clip one", StringComparison.Ordinal))
            {
                enteredFirst.TrySetResult();
                await releaseFirst.Task.WaitAsync(ct);
            }
            return new RawCompletion(null, Reply("Done."), model, new StopKind.Complete(), null, null);
        }) { AuthMethod = "plan" };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");

        var first = session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation);
        await enteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        // The CLI switches to a key: Clip 2 is admitted, then its preflight needs approval and can't be saved to wait.
        connector.AuthMethod = "api_key";
        var request2 = new AgentRequest("Tighten clip two", [], AgentAim.Clip(clip2));
        Assert.Null(await session.SendAsync(request2, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation));
        IReadOnlyList<AgentChatSession.RefusedRequest> refused = [];
        for (var attempt = 0; attempt < 500 && refused.Count == 0; attempt++)
        {
            refused = session.TakeRefusedRequests();
            if (refused.Count == 0) await Task.Delay(10, Cancellation);
        }
        var refusal = Assert.Single(refused);
        Assert.Equal("Tighten clip two", refusal.Request.Text);
        Assert.Equal(AgentChatSession.ChatFullReason, refusal.Reason);
        Assert.False(session.Status is AgentChatSession.SessionStatus.Failed { Message: AgentChatSession.ChatFullReason });

        releaseFirst.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        lock (calls) Assert.DoesNotContain(calls, call => call.Contains("Tighten clip two", StringComparison.Ordinal));
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten clip two");
        Assert.Empty(session.TakeRefusedRequests());
    }

    [Fact]
    public async Task RejectedSaveProposalRollsOutOfMemoryBeforeOtherClipSaves()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var reply1 = Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!]);
        var reply2 = Reply(two["clip2Say"]!.GetValue<string>(), true, [two["clip2Proposal"]!]);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            var current = CurrentMessage(request.Instruction);
            var reply = current.Contains(two["clip1Request"]!.GetValue<string>(), StringComparison.Ordinal) ? reply1 : reply2;
            return Task.FromResult(new RawCompletion(null, reply.DeepClone(), model, new StopKind.Complete(), null, null));
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        Project? persisted = null;
        var saveCalls = 0;
        session.SaveProposal = next =>
        {
            if (Interlocked.Increment(ref saveCalls) == 1)
                return null;
            Volatile.Write(ref persisted, next);
            return next;
        };

        await session.SendAsync(new(two["clip1Request"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        await session.SendAsync(new(two["clip2Request"]!.GetValue<string>(), [], AgentAim.Clip(clip2)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);

        var finalSaved = Volatile.Read(ref persisted);
        Assert.NotNull(finalSaved);
        Assert.DoesNotContain(session.Project.ClipControls, control => control.ClipId == clip1 && control.Speed > 1.0);
        Assert.DoesNotContain(finalSaved!.ClipControls, control => control.ClipId == clip1 && control.Speed > 1.0);
        Assert.Empty(session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == two["clip1Request"]!.GetValue<string>()).Changes);
        Assert.Empty(finalSaved.AgentThread!.Turns.Single(turn => turn.Request.Text == two["clip1Request"]!.GetValue<string>()).Changes);
        Assert.Equal("softSkin", finalSaved.ClipControls.Single(control => control.ClipId == clip2).ColorGrade!.Preset);
        Assert.Single(finalSaved.AgentThread.Turns.Single(turn => turn.Request.Text == two["clip2Request"]!.GetValue<string>()).Changes);
    }

    [Fact]
    public async Task RefusedProposalSaveIsAFailedToolCall()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var proposal = Reply(two["clip1Say"]!.GetValue<string>(), false, [two["clip1Proposal"]!]);
        var instructions = new List<string>();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            lock (instructions) instructions.Add(request.Instruction);
            var reply = instructions.Count == 1 ? proposal : Reply("Stopped there.", true);
            return Task.FromResult(new RawCompletion(null, reply.DeepClone(), model, new StopKind.Complete(), null, null));
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture") { SaveProposal = _ => null };

        await session.SendAsync(new(two["clip1Request"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        var turn = session.Project.AgentThread!.Turns.Single();
        var step = turn.Steps.Single(item => item.Tool == "propose_timeline");
        Assert.False(step.Ok);
        Assert.Contains("This change couldn't be saved, so it wasn't made.", step.Digest, StringComparison.Ordinal);
        Assert.Empty(turn.Changes);
        lock (instructions) Assert.Contains("This change couldn't be saved, so it wasn't made.", instructions[^1], StringComparison.Ordinal);
    }

    [Fact]
    public async Task RevisionRestoringSharedWordIsRefusedWhileOtherClipRuns()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var vector = fixture["revisionSharedWordRefusal"]!;
        var clip2StartWord = vector["clip2StartWordId"]!.GetValue<string>();
        var sharedWord = vector["sharedWordId"]!.GetValue<string>();
        project = project with
        {
            Edits = project.Edits with
            {
                Clips = project.Edits.Clips.Select(clip => clip.Id == clip2 ? clip with { StartWordId = clip2StartWord } : clip).ToArray()
            }
        };

        var soloRequest = vector["soloRequest"]!.GetValue<string>();
        var revisionRequest = vector["revisionRequest"]!.GetValue<string>();
        var clip2Request = vector["clip2Request"]!.GetValue<string>();
        var expectedRefusal = vector["expectedRefusal"]!.GetValue<string>();
        var soloReply = Reply("Cut shared word on Clip 1.", true, [vector["soloProposal"]!]);
        var clip2Reply = Reply("Warmed up Clip 2.", true, [vector["clip2Proposal"]!]);

        string? soloTurnId = null;
        var barrier = new BarrierState();
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseRevision = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var revisionDone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            if (current.Contains(soloRequest, StringComparison.Ordinal))
                return new RawCompletion(null, soloReply.DeepClone(), model, new StopKind.Complete(), null, null);
            if (current.Contains(revisionRequest, StringComparison.Ordinal))
            {
                if (barrier.Enter(clip1) == 2) bothIn.TrySetResult();
                await releaseRevision.Task.WaitAsync(ct);
                barrier.Leave(clip1);
                var proposal = vector["revisionProposal"]!.DeepClone().AsObject();
                proposal["args"]!.AsObject()["revises"] = soloTurnId!;
                return new RawCompletion(null, Reply("Tried to revise Clip 1.", true, [proposal]), model, new StopKind.Complete(), null, null);
            }
            if (barrier.Enter(clip2) == 2) bothIn.TrySetResult();
            await releaseClip2.Task.WaitAsync(ct);
            barrier.Leave(clip2);
            return new RawCompletion(null, clip2Reply.DeepClone(), model, new StopKind.Complete(), null, null);
        });

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new(soloRequest, [], AgentAim.Clip(clip1)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Contains(sharedWord, session.Project.Edits.CutWordIds);
        soloTurnId = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == soloRequest).Id;

        var run2 = session.SendAsync(new(clip2Request, [], AgentAim.Clip(clip2)), Cancellation);
        await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
        var run1 = session.SendAsync(new(revisionRequest, [], AgentAim.Clip(clip1)), Cancellation);
        await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        releaseRevision.SetResult();
        await WaitUntilAsync(() => session.Project.AgentThread!.Turns.Any(turn => turn.Request.Text == revisionRequest && turn.Steps.Count > 0), Cancellation);
        Assert.Contains(sharedWord, session.Project.Edits.CutWordIds);
        revisionDone.SetResult();

        releaseClip2.SetResult();
        await run1;
        await run2;
        await session.WaitUntilIdleAsync(Cancellation);

        var revTurn = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == revisionRequest);
        Assert.Contains(revTurn.Steps, step => !step.Ok && step.Digest.Contains(expectedRefusal, StringComparison.Ordinal));
        Assert.Contains(sharedWord, session.Project.Edits.CutWordIds);
        Assert.DoesNotContain(session.Project.ClipControls, control => control.ClipId == clip1 && control.Speed > 1.0);
        Assert.Equal("softSkin", session.Project.ClipControls.Single(control => control.ClipId == clip2).ColorGrade!.Preset);
    }

    [Fact]
    public async Task QueuedSkillBehindQuestionSurvivesCloseAndReopen()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/skill-queued-question.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var firstMessage = fixture["firstMessage"]!.GetValue<string>();
        var skillName = fixture["skillName"]!.GetValue<string>();
        var skillMessage = fixture["skillMessage"]!.GetValue<string>();
        var skillFinish = fixture["skillFinish"]!.GetValue<string>();
        var firstReply = fixture["firstQuestion"]!;
        var connector1 = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
            Task.FromResult(new RawCompletion(null, firstReply.DeepClone(), model, new StopKind.Complete(), null, null)));

        var session1 = new AgentChatSession(project, FixtureLoader.SharedRoot, connector1, "fixture");
        await session1.SendAsync(new(firstMessage, [], AgentAim.Clip(clip1)), Cancellation);
        Assert.Single(session1.OpenQuestions);

        var skill = new ResolvedSkill(skillName, $"Apply {skillName}.");
        await session1.SendAsync(new(skillMessage, [], AgentAim.Clip(clip1), Skill: skill), Cancellation);
        Assert.Single(session1.QueuedRequests);
        var persistedTurn = Assert.Single(session1.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued);
        Assert.Equal(skillMessage, persistedTurn.Request.Text);
        Assert.Equal(skillName, persistedTurn.Request.Skill?.Name);
        Assert.Equal(AgentAim.Clip(clip1), persistedTurn.Request.Aim);

        var json = ProjectSerialization.Serialize(session1.Project);
        Assert.Equal(10, JsonNode.Parse(json)!["schemaVersion"]!.GetValue<int>());
        Assert.Equal(VoxClipErrorCode.ProjectTooNew, Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(json, 9)).Code);
        Assert.Throws<VoxClipException>(() => ProjectSerialization.Validate(ProjectSerialization.Deserialize(json) with { SchemaVersion = 8 }));

        // Close and reopen: interrupted running turns stop, queued turn survives, and nothing runs.
        var reopenedProject = AgentTurns.RecoveringAfterRelaunch(ProjectSerialization.Deserialize(json));
        var callsOnReopen = 0;
        var skillReply = Reply(skillFinish, true);
        var connector2 = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
        {
            Interlocked.Increment(ref callsOnReopen);
            return Task.FromResult(new RawCompletion(null, skillReply.DeepClone(), model, new StopKind.Complete(), null, null));
        });
        var session2 = new AgentChatSession(reopenedProject, FixtureLoader.SharedRoot, connector2, "fixture");
        Assert.Single(session2.QueuedRequests);
        Assert.Equal(skillMessage, session2.QueuedRequests[0].Request.Text);
        Assert.Equal(skillName, session2.QueuedRequests[0].Request.Skill?.Name);
        Assert.Equal(AgentAim.Clip(clip1), session2.QueuedRequests[0].Request.Aim);
        Assert.True(session2.NeedsResume);
        Assert.Equal(0, Volatile.Read(ref callsOnReopen));

        // Removing with × on a reopened session removes the persisted queued turn without running anything.
        var sessionRemove = new AgentChatSession(reopenedProject, FixtureLoader.SharedRoot, connector2, "fixture");
        Assert.True(sessionRemove.RemoveQueued(sessionRemove.QueuedRequests[0].Id));
        Assert.Empty(sessionRemove.QueuedRequests);
        Assert.False(sessionRemove.NeedsResume);
        Assert.Equal(0, Volatile.Read(ref callsOnReopen));
        Assert.Equal(8, JsonNode.Parse(ProjectSerialization.Serialize(sessionRemove.Project))!["schemaVersion"]!.GetValue<int>());

        // Pressing Resume runs the queued /skill and completes it.
        session2.ResumeQueued();
        await session2.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(1, Volatile.Read(ref callsOnReopen));
        Assert.Empty(session2.QueuedRequests);
        Assert.False(session2.NeedsResume);
        Assert.Equal(AgentTurnState.Kept, session2.Project.AgentThread!.Turns.Single(turn => turn.Id == persistedTurn.Id).State);
        Assert.Equal(8, JsonNode.Parse(ProjectSerialization.Serialize(session2.Project))!["schemaVersion"]!.GetValue<int>());
    }

    [Fact]
    public async Task ClosingChatReleasesPausedQuestionAndQueuedHoldsAndResumingReacquires()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/skill-queued-question.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var firstMessage = fixture["firstMessage"]!.GetValue<string>();
        var skillName = fixture["skillName"]!.GetValue<string>();
        var skillMessage = fixture["skillMessage"]!.GetValue<string>();
        var skillFinish = fixture["skillFinish"]!.GetValue<string>();
        var pool = new AgentSpendPool(2.00m);
        var connector1 = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
            Task.FromResult(new RawCompletion(null, fixture["firstQuestion"]!.DeepClone(), model, new StopKind.Complete(), null, null)));

        var session1 = new AgentChatSession(project, FixtureLoader.SharedRoot, connector1, "fixture",
            spendBudget: pool, spendQuote: _ => 2.00m);
        await session1.SendAsync(new(firstMessage, [], AgentAim.Clip(clip1)), Cancellation);
        Assert.Single(session1.OpenQuestions);
        // A paused question holds nothing: answering it funds a new reply.
        Assert.Equal(2.00m, pool.Remaining);

        var skill = new ResolvedSkill(skillName, $"Apply {skillName}.");
        await session1.SendAsync(new(skillMessage, [], AgentAim.Clip(clip1), Skill: skill), Cancellation);
        Assert.Single(session1.QueuedRequests);
        Assert.Equal(2.00m, pool.Remaining);

        // Closing the chat clears the unanswered question and the queued request and holds nothing.
        session1.Close();
        Assert.Equal(2.00m, pool.Remaining);
        Assert.Empty(session1.OpenQuestions);

        // Reopening takes no hold until Resume; resuming reacquires the hold and releases it on finish.
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var skillReply = Reply(skillFinish, true);
        var connector2 = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, ct) =>
        {
            entered.TrySetResult();
            await release.Task.WaitAsync(ct);
            return new RawCompletion(null, skillReply.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var reopened = AgentTurns.RecoveringAfterRelaunch(session1.Project);
        var session2 = new AgentChatSession(reopened, FixtureLoader.SharedRoot, connector2, "fixture",
            spendBudget: pool, spendQuote: _ => 2.00m);
        Assert.Equal(2.00m, pool.Remaining);
        Assert.True(session2.NeedsResume);
        session2.ResumeQueued();
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(0m, pool.Remaining);
        release.SetResult();
        await session2.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(2.00m, pool.Remaining);
    }

    [Fact]
    public async Task CancellingDuringCliAuthProbePreflightReleasesHoldAndMarksStopped()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var pool = new AgentSpendPool(2.00m);
        var enteredProbe = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
            Task.FromResult(new RawCompletion(null, Reply("Done after retry.", true), model, new StopKind.Complete(), null, null)))
        {
            StatusProbe = async (callIndex, ct) =>
            {
                if (callIndex == 1)
                {
                    enteredProbe.TrySetResult();
                    try { await Task.Delay(Timeout.InfiniteTimeSpan, ct); }
                    catch (OperationCanceledException) when (ct.IsCancellationRequested)
                    {
                        throw new LlmException(new LlmError(LlmErrorKind.Cancelled, VoxClipErrorCode.Cancelled, "Cancelled."));
                    }
                }
                return new ConnectorStatus.Ready();
            }
        };

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture",
            spendBudget: pool, spendQuote: _ => 2.00m);
        var running = session.SendAsync(new("Work on Clip 1", [], AgentAim.Clip(clip1)), Cancellation);
        await enteredProbe.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(0m, pool.Remaining);
        Assert.True(session.IsRunning);

        session.Stop();
        await running.WaitAsync(TimeSpan.FromSeconds(3), Cancellation);
        Assert.False(session.IsRunning);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Equal(2.00m, pool.Remaining);

        // A later request can now take the released hold and finish cleanly.
        await session.SendAsync(new("Follow up on Clip 1", [], AgentAim.Clip(clip1)), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(2.00m, pool.Remaining);
        Assert.Single(session.Project.AgentThread!.Turns);
    }

    [Fact]
    public async Task CancellingOneTurnSendStopsOnlyThatTurnAndNeverOtherClip()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var reply1 = Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!]);
        var reply2 = Reply(two["clip2Say"]!.GetValue<string>(), true, [two["clip2Proposal"]!]);

        // Case 1: Cancel Clip 1's send while both Clip 1 and Clip 2 are running.
        {
            var barrier = new BarrierState();
            var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var clip2Cancelled = false;

            var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
            {
                var current = CurrentMessage(request.Instruction);
                if (current.Contains("Cancel Clip 1", StringComparison.Ordinal))
                {
                    if (barrier.Enter(clip1) == 2) bothIn.TrySetResult();
                    await Task.Delay(Timeout.InfiniteTimeSpan, ct);
                    return new RawCompletion(null, reply1.DeepClone(), model, new StopKind.Complete(), null, null);
                }
                if (barrier.Enter(clip2) == 2) bothIn.TrySetResult();
                try
                {
                    await releaseClip2.Task.WaitAsync(ct);
                }
                catch (OperationCanceledException)
                {
                    clip2Cancelled = true;
                    throw;
                }
                barrier.Leave(clip2);
                return new RawCompletion(null, reply2.DeepClone(), model, new StopKind.Complete(), null, null);
            });

            var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
            using var cts1 = CancellationTokenSource.CreateLinkedTokenSource(Cancellation);
            var send1 = session.SendAsync(new("Cancel Clip 1", [], AgentAim.Clip(clip1)), cts1.Token);
            await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
            var send2 = session.SendAsync(new("Keep Clip 2", [], AgentAim.Clip(clip2)), Cancellation);
            await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

            await cts1.CancelAsync();
            await send1.WaitAsync(TimeSpan.FromSeconds(3), Cancellation);

            // Clip 2 must still be running untouched.
            Assert.False(clip2Cancelled);
            Assert.Contains(session.RunningTurns, run => run.Scope == new AgentChatScope.Clip(clip2));
            releaseClip2.SetResult();
            await send2.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            await session.WaitUntilIdleAsync(Cancellation);

            Assert.False(clip2Cancelled);
            Assert.Equal("softSkin", session.Project.ClipControls.Single(c => c.ClipId == clip2).ColorGrade!.Preset);
            Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Single(t => t.Request.Text == "Cancel Clip 1").State);
        }

        // Case 2: Cancel Clip 1's send token after Clip 1 finishes while Clip 2 is still running.
        {
            var barrier = new BarrierState();
            var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var clip2Cancelled = false;

            var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
            {
                var current = CurrentMessage(request.Instruction);
                if (current.Contains("Finish Clip 1", StringComparison.Ordinal))
                {
                    if (barrier.Enter(clip1) == 2) bothIn.TrySetResult();
                    await releaseClip1.Task.WaitAsync(ct);
                    barrier.Leave(clip1);
                    return new RawCompletion(null, reply1.DeepClone(), model, new StopKind.Complete(), null, null);
                }
                if (barrier.Enter(clip2) == 2) bothIn.TrySetResult();
                try
                {
                    await releaseClip2.Task.WaitAsync(ct);
                }
                catch (OperationCanceledException)
                {
                    clip2Cancelled = true;
                    throw;
                }
                barrier.Leave(clip2);
                return new RawCompletion(null, reply2.DeepClone(), model, new StopKind.Complete(), null, null);
            });

            var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
            using var cts1 = CancellationTokenSource.CreateLinkedTokenSource(Cancellation);
            var send1 = session.SendAsync(new("Finish Clip 1", [], AgentAim.Clip(clip1)), cts1.Token);
            await WaitUntilAsync(() => session.RunningTurns.Count >= 1, Cancellation);
            var send2 = session.SendAsync(new("Keep Clip 2 running", [], AgentAim.Clip(clip2)), Cancellation);
            await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

            releaseClip1.SetResult();
            await WaitUntilAsync(() => session.Project.ClipControls.Any(c => c.ClipId == clip1 && c.Speed > 1.0), Cancellation);
            await cts1.CancelAsync();
            await send1.WaitAsync(TimeSpan.FromSeconds(3), Cancellation);

            Assert.False(clip2Cancelled);
            Assert.Contains(session.RunningTurns, run => run.Scope == new AgentChatScope.Clip(clip2));
            releaseClip2.SetResult();
            await send2.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            await session.WaitUntilIdleAsync(Cancellation);

            Assert.False(clip2Cancelled);
            Assert.Equal("softSkin", session.Project.ClipControls.Single(c => c.ClipId == clip2).ColorGrade!.Preset);
        }
    }

    [Fact]
    public async Task TransientPreflightFailureStartsNextQueuedRequestImmediately()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var enteredFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thirdRan = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            if (current.Contains("First queued chain", StringComparison.Ordinal))
            {
                enteredFirst.TrySetResult();
                await releaseFirst.Task.WaitAsync(ct);
                return new RawCompletion(null, Reply("First done.", true), model, new StopKind.Complete(), null, null);
            }
            if (current.Contains("Third queued chain", StringComparison.Ordinal))
            {
                thirdRan.TrySetResult();
                return new RawCompletion(null, Reply("Third done.", true), model, new StopKind.Complete(), null, null);
            }
            return new RawCompletion(null, Reply("Unexpected.", true), model, new StopKind.Complete(), null, null);
        })
        {
            StatusProbe = (callIndex, _) => Task.FromResult<ConnectorStatus>(callIndex == 2
                ? new ConnectorStatus.Unavailable("Transient blip")
                : new ConnectorStatus.Ready())
        };

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var run1 = session.SendAsync(new("First queued chain", [], AgentAim.Clip(clip1)), Cancellation);
        await enteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.SendAsync(new("Second fails preflight", [], AgentAim.Clip(clip1)), Cancellation);
        await session.SendAsync(new("Third queued chain", [], AgentAim.Clip(clip1)), Cancellation);
        Assert.Equal(2, session.QueuedRequests.Count);

        releaseFirst.SetResult();
        await thirdRan.Task.WaitAsync(TimeSpan.FromSeconds(3), Cancellation);
        await run1.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);

        Assert.Empty(session.QueuedRequests);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Contains(turns, t => t.Request.Text == "First queued chain" && t.State == AgentTurnState.Kept);
        Assert.Contains(turns, t => t.Request.Text == "Third queued chain" && t.State == AgentTurnState.Kept);
        Assert.DoesNotContain(turns, t => t.Request.Text == "Second fails preflight");
    }

    private sealed record TwoClipRig(AgentChatSession Session, string Clip1, string Clip2, List<string> Calls,
        TaskCompletionSource EnteredFirst, TaskCompletionSource ReleaseFirst, TaskCompletionSource EnteredSecond);

    private static TwoClipRig GatedTwoClipRig(Func<AgentRequest, decimal>? spendQuote = null)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var calls = new List<string>();
        var enteredFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var enteredSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            lock (calls) calls.Add(current);
            if (current.Contains("Tighten clip one", StringComparison.Ordinal))
            {
                enteredFirst.TrySetResult();
                await releaseFirst.Task.WaitAsync(ct);
                return new RawCompletion(null, Reply("Clip one done.", true), model, new StopKind.Complete(), null, null);
            }
            enteredSecond.TrySetResult();
            await Task.Delay(Timeout.Infinite, ct);
            return new RawCompletion(null, Reply("Clip two done.", true), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", spendQuote: spendQuote);
        return new(session, fixture["clip1"]!.GetValue<string>(), fixture["clip2"]!.GetValue<string>(), calls, enteredFirst, releaseFirst, enteredSecond);
    }

    private sealed record ApprovalRig(AgentChatSession Session, List<string> Calls);

    // Clip 1 runs on a CLI seat with a follow-up queued behind it. The CLI then switches to an API key and
    // Clip 2's check asks for spending approval while Clip 1 still runs. Returns once Clip 1 has finished.
    private static async Task<ApprovalRig> ApprovalPendingWhenClipOneFinishesAsync(CancellationToken cancellation)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var calls = new List<string>();
        var enteredFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            lock (calls) calls.Add(current);
            if (current.Contains("Tighten clip one", StringComparison.Ordinal))
            {
                enteredFirst.TrySetResult();
                await releaseFirst.Task.WaitAsync(ct);
            }
            return new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        _ = session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), cancellation);
        await enteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.SendAsync(new("Clip one follow-up", [], AgentAim.Clip(clip1)), cancellation);
        connector.AuthMethod = "api_key";
        await session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(clip2)), cancellation);
        var deadline = DateTimeOffset.UtcNow.AddSeconds(5);
        while (session.QueuedRequests.Count < 2 && DateTimeOffset.UtcNow < deadline) await Task.Delay(5, cancellation);
        Assert.Equal(2, session.QueuedRequests.Count);
        releaseFirst.SetResult();
        // Bounded: a promoted entry that never launches would keep clip one's scope busy forever.
        deadline = DateTimeOffset.UtcNow.AddSeconds(5);
        while (session.IsRunning && DateTimeOffset.UtcNow < deadline) await Task.Delay(5, cancellation);
        return new(session, calls);
    }

    [Fact]
    public async Task AcceptingSpendLaunchesRequestsThatWaitedBehindTheCard()
    {
        var rig = await ApprovalPendingWhenClipOneFinishesAsync(Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(rig.Session.Status);
        await rig.Session.RespondAsync(approval.Approval, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        var turns = rig.Session.Project.AgentThread!.Turns;
        Assert.Contains(turns, turn => turn.Request.Text == "Clip one follow-up" && turn.State == AgentTurnState.Kept);
        Assert.Contains(turns, turn => turn.Request.Text == "Tighten clip two" && turn.State == AgentTurnState.Kept);
        Assert.Empty(rig.Session.QueuedRequests);
        lock (rig.Calls) Assert.Equal(3, rig.Calls.Count);
    }

    [Fact]
    public async Task DecliningSpendDropsTheRequestThatAskedAndKeepsTheRestQueued()
    {
        var rig = await ApprovalPendingWhenClipOneFinishesAsync(Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(rig.Session.Status);
        await rig.Session.RespondAsync(approval.Approval, false, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Equal(["Clip one follow-up"], rig.Session.QueuedRequests.Select(item => item.Request.Text));
        var turns = rig.Session.Project.AgentThread!.Turns;
        Assert.Equal(["Clip one follow-up"], turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text));
        Assert.DoesNotContain(turns, turn => turn.Request.Text == "Tighten clip two");
        Assert.False(rig.Session.IsRunning);
        lock (rig.Calls) Assert.Single(rig.Calls);
    }

    [Fact]
    public void ChatChargeFollowsTheSharedCases()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/chat-charge-cases.json"))!;
        foreach (var item in vector["cases"]!.AsArray())
        {
            var usage = item!["usage"]!.AsArray().Select(entry => entry is null ? null : new LlmUsage(
                entry["input"]?.GetValue<long>(), entry["output"]?.GetValue<long>(),
                entry["cacheRead"]?.GetValue<long>(), entry["cacheWrite"]?.GetValue<long>())).ToArray();
            var connector = item["connector"]!.GetValue<string>() switch
            {
                "codex" => ConnectorId.Codex,
                "claude-code" => ConnectorId.ClaudeCode,
                "openai" => ConnectorId.OpenAI,
                _ => ConnectorId.Anthropic,
            };
            var charge = AgentChatPricing.ChatChargeUsd(usage, connector, item["model"]!.GetValue<string>(), FixtureLoader.SharedRoot,
                decimal.Parse(item["quoteUSD"]!.GetValue<string>(), CultureInfo.InvariantCulture));
            Assert.True(decimal.Parse(item["chargeUSD"]!.GetValue<string>(), CultureInfo.InvariantCulture) == charge, item["name"]!.GetValue<string>());
        }
    }

    [Fact]
    public async Task PaidChatReplyChargesTheBudgetSoTheNextSendWaitsAtTheCap()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/chat-charge-cases.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var pool = new AgentSpendPool(0.06m);
        var requests = 0;
        var connector = new ScriptedConnector(ConnectorId.Anthropic, (request, model, ct) =>
        {
            Interlocked.Increment(ref requests);
            return Task.FromResult(new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null));
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "claude-sonnet-5-5", spendBudget: pool);

        await session.SendAsync(new("First pass", [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        await session.RespondAsync(approval.Approval, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Equal(0m, pool.Remaining);
        var first = session.Project.AgentThread!.Turns.First();
        Assert.Contains(first.Events, item => item.Kind == AgentEventKind.Bought &&
            item.UndoName == vector["eventUndoName"]!.GetValue<string>() && item.Target == vector["label"]!.GetValue<string>());
        Assert.Equal(0.06m, AgentOffers.Spent(session.Project));

        await session.SendAsync(new("Second pass", [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(1, Volatile.Read(ref requests));
        var waiting = Assert.Single(session.QueuedRequests);
        Assert.Equal("Second pass", waiting.Request.Text);
        Assert.IsType<AgentChatScheduler.QueuePlacement.WaitingForCap>(waiting.Placement);
    }

    private sealed record PaidTurnRig(AgentChatSession Session, AgentSpendPool Pool, Func<int> Requests, Func<IReadOnlyList<string>> Instructions,
        TaskCompletionSource Release, Task Running, string Clip1);

    // A paid Clip 1 turn holds its quote and waits inside its first reply. A warm-up turn approves spending first
    // and charges its own $0.06.
    private static async Task<PaidTurnRig> PaidTurnInFlightAsync(decimal cap, int replies, CancellationToken cancellation)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var pool = new AgentSpendPool(cap);
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var instructions = new List<string>();
        var connector = new ScriptedConnector(ConnectorId.Anthropic, async (request, model, ct) =>
        {
            int count;
            lock (instructions)
            {
                instructions.Add(request.Instruction);
                count = instructions.Count;
            }
            if (count > replies + 1) throw new InvalidOperationException("No more scripted replies.");
            if (count == 2)
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(ct);
            }
            return new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "claude-sonnet-5-5", spendBudget: pool);
        await session.SendAsync(new("Warm up", [], AgentAim.Clip(clip2)), cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        if (session.Status is AgentChatSession.SessionStatus.ApprovalRequired approval)
            await session.RespondAsync(approval.Approval, true, cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        var running = session.SendAsync(new("First pass", [], AgentAim.Clip(clip1)), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        return new(session, pool, () => { lock (instructions) return instructions.Count; },
            () => { lock (instructions) return instructions.ToArray(); }, release, running, clip1);
    }

    [Fact]
    public async Task SteeringAPaidTurnPastTheCapIsRefusedAndNothingIsSent()
    {
        var rig = await PaidTurnInFlightAsync(0.12m, 1, Cancellation);
        Assert.Equal(0m, rig.Pool.Remaining);

        var refusal = await rig.Session.SteerAsync(new("Also trim the ending", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        Assert.Equal("Needs $0.06 more — $0.00 left of $0.12 cap. Nothing was sent.", refusal);
        rig.Release.SetResult();
        await rig.Running.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Equal(2, rig.Requests());
        Assert.DoesNotContain(rig.Instructions(), instruction => instruction.Contains("Also trim the ending", StringComparison.Ordinal));
    }

    [Fact]
    public async Task SteeringAPaidTurnHoldsItsStepQuote()
    {
        var rig = await PaidTurnInFlightAsync(1m, 2, Cancellation);
        var before = rig.Pool.Remaining;

        var refusal = await rig.Session.SteerAsync(new("Also trim the ending", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        Assert.Null(refusal);
        Assert.Equal(before - 0.06m, rig.Pool.Remaining);
        rig.Release.SetResult();
        await rig.Running.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
    }

    private static JsonNode SessionMoney(string name) =>
        JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/chat-charge-cases.json"))!["sessions"]![name]!;

    private static JsonObject ShouldTrim() => new() { ["text"] = "Should I trim?", ["answers"] = new JsonArray("Yes", "No") };

    private sealed record ApprovedPaidRig(AgentChatSession Session, AgentSpendPool Pool, ScriptedConnector Connector, string Clip1, Task Running);

    // Starts a paid "First pass" on Clip 1 and allows spending when asked, so that turn holds its own quote.
    // `replies` answers each request, numbered from 1; `Running` ends when the turn stops or pauses.
    private static async Task<ApprovedPaidRig> ApprovedPaidTurnAsync(decimal cap, Func<int, string, CancellationToken, Task<RawCompletion>> replies,
        Func<Project, Project>? prepare = null)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        if (prepare is not null) project = prepare(project);
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var pool = new AgentSpendPool(cap);
        var calls = 0;
        var connector = new ScriptedConnector(ConnectorId.Anthropic, (request, model, ct) => replies(Interlocked.Increment(ref calls), model, ct));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "claude-sonnet-5-5", spendBudget: pool);
        await session.SendAsync(new("First pass", [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        var running = session.RespondAsync(approval.Approval, true, Cancellation);
        return new(session, pool, connector, clip1, running);
    }

    [Fact]
    public async Task PausingSettlesTheFirstHoldAndDeliveredSteerHoldsAsOnePool()
    {
        var money = SessionMoney("pausePoolsSteerHolds");
        var usage = money["usage"]!.AsArray()
            .Select(item => new LlmUsage(item!["input"]!.GetValue<long>(), item["output"]!.GetValue<long>(), null, null)).ToArray();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var rig = await ApprovedPaidTurnAsync(Usd(money["capUSD"]!.GetValue<string>()), async (count, model, ct) =>
        {
            if (count == 1)
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(ct);
                return new RawCompletion(null, Reply("Working on it.", false), model, new StopKind.Complete(), usage[0], null);
            }
            return new RawCompletion(null, Reply("One question first.", question: ShouldTrim()), model, new StopKind.Complete(), usage[1], null);
        });
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Null(await rig.Session.SteerAsync(new("Also trim the ending", [], AgentAim.Clip(rig.Clip1)), Cancellation));
        release.SetResult();
        await rig.Running.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        var paused = Assert.Single(rig.Session.OpenQuestions);
        Assert.Contains("Also trim the ending", rig.Connector.Requests[^1].Instruction);
        // The steer was delivered, so both holds pay for the $0.09 together and neither keeps money reserved.
        Assert.Equal(Usd(money["spentUSD"]!.GetValue<string>()), rig.Pool.Spent);
        Assert.Equal(Usd(money["remainingUSD"]!.GetValue<string>()), rig.Pool.Remaining);
        rig.Session.Stop(paused.TurnId);
        Assert.Equal(Usd(money["remainingUSD"]!.GetValue<string>()), rig.Pool.Remaining);
    }

    [Fact]
    public async Task AQuestionWithUnknownUsageNeverChargesAnUnsentSteer()
    {
        var money = SessionMoney("unsentSteerAtQuestion");
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var rig = await ApprovedPaidTurnAsync(Usd(money["capUSD"]!.GetValue<string>()), async (count, model, ct) =>
        {
            entered.TrySetResult();
            await release.Task.WaitAsync(ct);
            return new RawCompletion(null, Reply("One question first.", question: ShouldTrim()), model, new StopKind.Complete(), null, null);
        });
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Null(await rig.Session.SteerAsync(new("Also trim the ending", [], AgentAim.Clip(rig.Clip1)), Cancellation));
        release.SetResult();
        await rig.Running.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        var paused = Assert.Single(rig.Session.OpenQuestions);
        Assert.Single(rig.Connector.Requests);
        var spent = Usd(money["spentUSD"]!.GetValue<string>());
        var remaining = Usd(money["remainingUSD"]!.GetValue<string>());
        Assert.Equal(spent, rig.Pool.Spent);
        Assert.Equal(remaining, rig.Pool.Remaining);
        rig.Session.Stop(paused.TurnId);
        Assert.Equal(spent, rig.Pool.Spent);
        Assert.Equal(remaining, rig.Pool.Remaining);
        var turn = rig.Session.Project.AgentThread!.Turns.Single(item => item.Id == paused.TurnId);
        Assert.Equal(["Bought: Chat reply · $0.06"], turn.Events.Where(item => item.Kind == AgentEventKind.Bought).Select(item => item.UndoName));
    }

    [Fact]
    public async Task AnsweringAPaidQuestionPastTheCapIsRefusedAndNothingIsSent()
    {
        var money = SessionMoney("answerPastTheCap");
        var rig = await ApprovedPaidTurnAsync(Usd(money["capUSD"]!.GetValue<string>()), (count, model, ct) =>
            Task.FromResult(new RawCompletion(null, count == 1 ? Reply("One question first.", question: ShouldTrim()) : Reply("Trimmed."),
                model, new StopKind.Complete(), null, null)));
        await rig.Running.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var paused = Assert.Single(rig.Session.OpenQuestions);
        var spent = Usd(money["spentUSD"]!.GetValue<string>());
        Assert.Equal(spent, rig.Pool.Spent);

        var refusal = await rig.Session.SendAsync(new("Yes", [], AgentAim.Clip(rig.Clip1)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(money["reason"]!.GetValue<string>(), refusal);
        Assert.Single(rig.Connector.Requests);
        Assert.Equal(paused.TurnId, Assert.Single(rig.Session.OpenQuestions).TurnId);
        Assert.Equal(spent, rig.Pool.Spent);
        Assert.Equal(0m, rig.Pool.Reserved);
        rig.Session.Stop(paused.TurnId);
    }

    [Fact]
    public async Task AnsweringAPaidQuestionHoldsAFreshReplyQuoteAndChargesOnlyThatReply()
    {
        var money = SessionMoney("answerFundsANewReply");
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var rig = await ApprovedPaidTurnAsync(Usd(money["capUSD"]!.GetValue<string>()), async (count, model, ct) =>
        {
            if (count == 1) return new RawCompletion(null, Reply("One question first.", question: ShouldTrim()), model, new StopKind.Complete(), null, null);
            entered.TrySetResult();
            await release.Task.WaitAsync(ct);
            return new RawCompletion(null, Reply("Trimmed."), model, new StopKind.Complete(), null, null);
        });
        await rig.Running.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var paused = Assert.Single(rig.Session.OpenQuestions);

        var answering = rig.Session.SendAsync(new("Yes", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(Usd(money["remainingDuringAnswerUSD"]!.GetValue<string>()), rig.Pool.Remaining);
        release.SetResult();
        await answering.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Equal(Usd(money["spentUSD"]!.GetValue<string>()), rig.Pool.Spent);
        Assert.Equal(0m, rig.Pool.Reserved);
        var turn = rig.Session.Project.AgentThread!.Turns.Single(item => item.Id == paused.TurnId);
        Assert.Equal(money["boughtEvents"]!.AsArray().Select(item => item!.GetValue<string>()),
            turn.Events.Where(item => item.Kind == AgentEventKind.Bought).Select(item => item.UndoName));
    }

    [Fact]
    public async Task ARefusedTerminalSaveStillRecordsTheChargeDurably()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/evicted-spend-cases.json"))!["refusedSave"]!;
        var summary = new string('x', 600);
        // A protected pending row fills the thread close to its 2 MiB cap, so the final checkpoint with its long
        // summary is refused while the running row still fits.
        var rig = await ApprovedPaidTurnAsync(Usd(vector["capUSD"]!.GetValue<string>()), (_, model, _) =>
            Task.FromResult(new RawCompletion(null, Reply(summary), model, new StopKind.Complete(), null, null)),
            project =>
            {
                var thread = project.AgentThread ?? new AgentThread($"agent-{project.Id}", AgentMode.Propose, []);
                var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1_795_790_000), new AgentRequest("", []),
                    "anthropic", "claude-sonnet-5-5", "", [], AgentTurnState.Pending, [], [], []);
                thread = thread with { Turns = [.. thread.Turns, pad] };
                var room = AgentThreadWire.MaxBytes - AgentThreadWire.Size(thread) - 450;
                return project with { AgentThread = thread with { Turns = [.. thread.Turns.SkipLast(1), pad with { Request = new AgentRequest(new string('p', room), []) }] } };
            });
        await rig.Running.WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);

        Assert.Equal(Usd(vector["spentUSD"]!.GetValue<string>()), rig.Pool.Spent);
        Assert.DoesNotContain(rig.Session.Project.AgentThread!.Turns, turn => turn.Summary == summary);
        // What a reopened editor counts: surviving bought events plus the thread's evicted spend.
        Assert.Equal(Usd(vector["spentUSD"]!.GetValue<string>()), AgentOffers.Spent(rig.Session.Project));
        Assert.Equal(vector["evictedSpend"]!.GetValue<string>(), rig.Session.Project.AgentThread!.EvictedSpend);
    }

    [Fact]
    public async Task QueuedSeatRequestIsRequotedAndHeldWhenTheCliSwitchesToAKey()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var pool = new AgentSpendPool(5m);
        var enteredFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var enteredFollowUp = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFollowUp = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            if (current.Contains("Tighten clip one", StringComparison.Ordinal))
            {
                enteredFirst.TrySetResult();
                await releaseFirst.Task.WaitAsync(ct);
            }
            if (current.Contains("Clip one follow-up", StringComparison.Ordinal))
            {
                enteredFollowUp.TrySetResult();
                await releaseFollowUp.Task.WaitAsync(ct);
            }
            return new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null);
        }) { AuthMethod = "api_key" };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", spendBudget: pool);

        await session.SendAsync(new("Warm up", [], AgentAim.Clip(clip2)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        await session.RespondAsync(approval.Approval, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var afterWarmUp = pool.Remaining;

        connector.AuthMethod = "plan";
        var first = session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation);
        await enteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.SendAsync(new("Clip one follow-up", [], AgentAim.Clip(clip1)), Cancellation);
        Assert.Equal([0m], session.QueuedRequests.Select(item => item.SpendQuoteUsd));
        connector.AuthMethod = "api_key";
        releaseFirst.SetResult();
        await enteredFollowUp.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        var quote = AgentChatPricing.SpendQuoteUsd(ConnectorId.ClaudeCode, "fixture", FixtureLoader.SharedRoot, usesKey: true);
        Assert.True(quote > 0m);
        // Clip one ran on the seat and released its hold; only the follow-up holds now.
        Assert.Equal(afterWarmUp - quote, pool.Remaining);
        releaseFollowUp.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
    }

    [Fact]
    public async Task QueuedSendIntoAFullChatIsRefusedInline()
    {
        var rig = GatedTwoClipRig();
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var earlier = Enumerable.Range(1, 199).Select(index => new AgentTurn($"t{index}", AgentTurnKind.Agent, at, new($"Earlier request {index}", []),
            "claude-code", "fixture", "", [], AgentTurnState.Pending, [], [], [])).ToArray();
        var project = rig.Session.Project with { AgentThread = new AgentThread($"agent-{rig.Session.Project.Id}", AgentMode.Propose, earlier) };
        rig.Session.UpdateProject(project);

        var first = rig.Session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        await rig.EnteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var refusal = await rig.Session.SendAsync(new("Clip one follow-up", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        Assert.Equal("This chat is full. Start a new chat or remove queued requests.", refusal);
        Assert.Empty(rig.Session.QueuedRequests);

        rig.ReleaseFirst.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.DoesNotContain(rig.Session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Clip one follow-up");
        lock (rig.Calls) Assert.DoesNotContain(rig.Calls, call => call.Contains("Clip one follow-up", StringComparison.Ordinal));
    }

    [Fact]
    public async Task SendWithCancellationAlreadyRequestedNeverStartsAParallelTurn()
    {
        var rig = GatedTwoClipRig();
        var first = rig.Session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        await rig.EnteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        await rig.Session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(rig.Clip2)), cancelled.Token).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        rig.ReleaseFirst.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        lock (rig.Calls) Assert.DoesNotContain(rig.Calls, call => call.Contains("Tighten clip two", StringComparison.Ordinal));
        Assert.DoesNotContain(rig.Session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten clip two");
        Assert.Empty(rig.Session.QueuedRequests);
    }

    [Fact]
    public async Task CancellingBetweenSubmitAndLaunchNeverStartsTheTurn()
    {
        using var cancelDuringSubmit = new CancellationTokenSource();
        var rig = GatedTwoClipRig(request =>
        {
            if (request.Text == "Tighten clip two") cancelDuringSubmit.Cancel();
            return 0m;
        });
        var first = rig.Session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        await rig.EnteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        await rig.Session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(rig.Clip2)), cancelDuringSubmit.Token).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        rig.ReleaseFirst.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        lock (rig.Calls) Assert.DoesNotContain(rig.Calls, call => call.Contains("Tighten clip two", StringComparison.Ordinal));
        Assert.DoesNotContain(rig.Session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten clip two");
        Assert.Contains(rig.Session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten clip one" && turn.State == AgentTurnState.Kept);
    }

    [Fact]
    public async Task CancellingASecondSendLaterStopsOnlyThatTurn()
    {
        var rig = GatedTwoClipRig();
        var first = rig.Session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(rig.Clip1)), Cancellation);
        await rig.EnteredFirst.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        using var second = new CancellationTokenSource();
        await rig.Session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(rig.Clip2)), second.Token).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.EnteredSecond.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        second.Cancel();
        rig.ReleaseFirst.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        var turns = rig.Session.Project.AgentThread!.Turns;
        Assert.Contains(turns, turn => turn.Request.Text == "Tighten clip one" && turn.State == AgentTurnState.Kept);
        Assert.Contains(turns, turn => turn.Request.Text == "Tighten clip two" && turn.State == AgentTurnState.Stopped);
    }

    [Fact]
    public async Task RequestWaitingForFirstSpendApprovalIsSavedAsQueued()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var connector = new ScriptedConnector(ConnectorId.Anthropic, (request, model, ct) =>
            Task.FromResult(new RawCompletion(null, Reply("Clip one done.", true), model, new StopKind.Complete(), null, null)));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");

        await session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        var waiting = session.Project.AgentThread?.Turns ?? [];
        Assert.Equal(["Tighten clip one"], waiting.Select(turn => turn.Request.Text));
        Assert.Equal([AgentTurnState.Queued], waiting.Select(turn => turn.State));

        await session.RespondAsync(approval.Approval, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(waiting.Select(turn => turn.Id), turns.Select(turn => turn.Id));
        Assert.Equal([AgentTurnState.Kept], turns.Select(turn => turn.State));
    }

    [Fact]
    public async Task AllowingSpendWhileAnotherClipIsStillCheckingStartsBothWithoutAskingAgain()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var firstChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var connector = new ScriptedConnector(ConnectorId.Anthropic, (request, model, ct) =>
        {
            var say = CurrentMessage(request.Instruction).Contains("Tighten clip one", StringComparison.Ordinal) ? "Clip one done." : "Clip two done.";
            return Task.FromResult(new RawCompletion(null, Reply(say, true), model, new StopKind.Complete(), null, null));
        })
        {
            StatusProbe = async (callIndex, ct) =>
            {
                if (callIndex == 1)
                {
                    firstChecking.TrySetResult();
                    await releaseFirst.Task.WaitAsync(ct);
                }
                if (callIndex == 2)
                {
                    secondChecking.TrySetResult();
                    await releaseSecond.Task.WaitAsync(ct);
                }
                return new ConnectorStatus.Ready();
            }
        };

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var first = session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation);
        await firstChecking.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(clip2)), Cancellation);
        await secondChecking.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        releaseFirst.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);

        var allowed = session.RespondAsync(approval.Approval, true, Cancellation);
        releaseSecond.SetResult();
        await allowed.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.IsNotType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Contains(turns, t => t.Request.Text == "Tighten clip one" && t.State == AgentTurnState.Kept);
        Assert.Contains(turns, t => t.Request.Text == "Tighten clip two" && t.State == AgentTurnState.Kept);
        Assert.Empty(session.QueuedRequests);
    }
}
