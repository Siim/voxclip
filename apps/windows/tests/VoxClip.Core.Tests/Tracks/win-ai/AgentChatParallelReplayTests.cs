#pragma warning disable CS1591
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

    /// <summary>r16: a question ends its turn (#114), so the request queued behind it on the same clip starts at once and
    /// never answers it, and a /skill queues only behind a running same-clip turn. Another clip runs in parallel.</summary>
    [Fact]
    public async Task AQuestionEndsOnlyItsClipsTurnAndTheQueuedSkillRunsNext()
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
        // Follow-up and then /skill queue behind the running same-clip turn.
        await session.SendAsync(new(followUpMessage, [], AgentAim.Clip(clip1)), Cancellation);
        await session.SendAsync(new(skillMessage, [], AgentAim.Clip(clip1), Skill: skill), Cancellation);
        Assert.Equal([followUpMessage, skillMessage], session.QueuedRequests.Select(q => q.Request.Text).ToArray());

        // Another clip runs and finishes while Clip 1 still runs.
        await session.SendAsync(new(otherClipMessage, [], AgentAim.Clip(clip2)), Cancellation);
        bool OtherKept() => session.Project.AgentThread!.Turns.Any(t => t.Request.Text == otherClipMessage && t.State == AgentTurnState.Kept);
        for (var waited = 0; !OtherKept() && waited < 2000; waited++) await Task.Delay(5, Cancellation);
        Assert.True(OtherKept());
        Assert.Equal([followUpMessage, skillMessage], session.QueuedRequests.Select(q => q.Request.Text).ToArray());

        // Turn 1 asks Question 1 and ends -> follow-up starts at once, asks Question 2 and ends -> the skill runs next.
        releaseFirst.SetResult();
        await running;
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Empty(session.QueuedRequests);
        // The skill's turn is the latest on Clip 1, so neither question is open any more.
        Assert.Empty(session.OpenQuestions);
        Assert.Equal(["How tight?", "Which opening?"], session.Questions.Values.Select(q => q.Text).Order(StringComparer.Ordinal));
        var followUp = Assert.Single(connector.Requests, r => CurrentMessage(r.Instruction).Contains(followUpMessage, StringComparison.Ordinal));
        // A request queued before the question never answers it.
        Assert.DoesNotContain("You asked:", followUp.Instruction, StringComparison.Ordinal);
        Assert.Equal(4, connector.Requests.Count);

        var skillTurn = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(skillMessage, skillTurn.Request.Text);
        Assert.Equal(skill, skillTurn.Request.Skill);
        var instruction = connector.Requests[^1].Instruction;
        // The skill goes as data on the message's JSON line (#113, ADR-R57), never as prompt prose.
        Assert.DoesNotContain("The creator's skill for this request:", instruction, StringComparison.Ordinal);
        var skillLines = instruction.Split('\n');
        var dataLine = Array.IndexOf(skillLines, "CURRENT USER MESSAGE AND CONTEXT (data)");
        Assert.True(dataLine >= 0);
        var message = JsonNode.Parse(skillLines[dataLine + 1])!;
        Assert.Equal(skill.Name, message["skill"]?["name"]?.GetValue<string>());
        Assert.Equal(skill.Text, message["skill"]?["text"]?.GetValue<string>());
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

    /// <summary>r21 A6 (GATE1, REGRESSIONS2): a gate that commits a steered aim takes the commit lock, as every row writer
    /// does, so another run's proposal save can't put the old row back over it. Run P on Clip 1 applies a proposal whose save
    /// is held open; meanwhile run S on Clip 2, steered to Clip 3, reaches its next gate. Once the save is done and S's step
    /// goes out, S's row says Clip 3.</summary>
    [Fact]
    public async Task AGateCommitIsNeverOverwrittenByAnotherRunsProposalSave()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var clip3 = fixture["clip3"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var proposal = Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!]);
        // A progress-only step saves nothing, so S's next gate is the first thing it does while P's save is open.
        var reading = JsonNode.Parse("""{"say":"Looking at the clip.","calls":[],"done":false}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var sStep1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseS1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sStep2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseS2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var pIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseP = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sCalls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            if (CurrentMessage(request.Instruction).Contains(two["clip1Request"]!.GetValue<string>(), StringComparison.Ordinal))
            {
                pIn.TrySetResult();
                await releaseP.Task.WaitAsync(ct);
                return new RawCompletion(null, proposal.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            switch (Interlocked.Increment(ref sCalls))
            {
                case 1:
                    sStep1.TrySetResult();
                    await releaseS1.Task.WaitAsync(ct);
                    return new RawCompletion(null, reading.DeepClone(), model, new StopKind.Complete(), null, null);
                case 2:
                    sStep2.TrySetResult();
                    await releaseS2.Task.WaitAsync(ct);
                    return new RawCompletion(null, done.DeepClone(), model, new StopKind.Complete(), null, null);
                default:
                    return new RawCompletion(null, done.DeepClone(), model, new StopKind.Complete(), null, null);
            }
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var inSave = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var releaseSave = new ManualResetEventSlim(false);
        session.SaveProposal = next =>
        {
            if (inSave.TrySetResult()) releaseSave.Wait(TimeSpan.FromSeconds(5));
            return next;
        };
        Task<string?>? s = null, p = null;
        try
        {
            s = session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(clip2)), Cancellation);
            await sStep1.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            var rowId = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Tighten clip two").Id;
            Assert.Null(await session.SteerAsync(new("Work on clip three instead.", [], AgentAim.Clip(clip3)), Cancellation));
            p = session.SendAsync(new(two["clip1Request"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), Cancellation);
            await pIn.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            releaseP.TrySetResult();
            await inSave.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            // S reaches its gate while P's save is open.
            releaseS1.TrySetResult();
            await Task.WhenAny(sStep2.Task, Task.Delay(300, Cancellation));
            releaseSave.Set();
            await sStep2.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            await WaitUntilAsync(() => session.Project.AgentThread!.Turns.Any(turn => turn.Request.Text == two["clip1Request"]!.GetValue<string>() &&
                turn.State != AgentTurnState.Running), Cancellation);
            Assert.Equal(AgentAim.Clip(clip3), session.Project.AgentThread!.Turns.Single(turn => turn.Id == rowId).Request.Aim);
        }
        finally { releaseSave.Set(); releaseP.TrySetResult(); releaseS1.TrySetResult(); releaseS2.TrySetResult(); }
        await s!.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await p!.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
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

    /// <summary>r16: a skill never waits on a question (#114), so this one waits on metered billing, as an ordinary held
    /// row.</summary>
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

        connector1.AuthMethod = "api_key";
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
        // A reader refuses a queued turn below v10 with the other v10 fields.
        var downgraded = JsonNode.Parse(json)!;
        downgraded["schemaVersion"] = 9;
        Assert.Equal("agentThread: queued chat turns need schema version 10",
            Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(downgraded.ToJsonString())).Message);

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

    /// <summary>r16: a question ends its turn (#114) and lives only in its session, so closing clears it with the queued
    /// request, and the reopened chat shows no question. The skill waits on metered billing as an ordinary held row.</summary>
    [Fact]
    public async Task ClosingChatClearsTheQuestionAndQueuedRequestUntilResume()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/skill-queued-question.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var firstMessage = fixture["firstMessage"]!.GetValue<string>();
        var skillName = fixture["skillName"]!.GetValue<string>();
        var skillMessage = fixture["skillMessage"]!.GetValue<string>();
        var skillFinish = fixture["skillFinish"]!.GetValue<string>();
        var connector1 = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
            Task.FromResult(new RawCompletion(null, fixture["firstQuestion"]!.DeepClone(), model, new StopKind.Complete(), null, null)));

        var session1 = new AgentChatSession(project, FixtureLoader.SharedRoot, connector1, "fixture");
        await session1.SendAsync(new(firstMessage, [], AgentAim.Clip(clip1)), Cancellation);
        Assert.Single(session1.OpenQuestions);

        connector1.AuthMethod = "api_key";
        var skill = new ResolvedSkill(skillName, $"Apply {skillName}.");
        await session1.SendAsync(new(skillMessage, [], AgentAim.Clip(clip1), Skill: skill), Cancellation);
        Assert.Single(session1.QueuedRequests);
        Assert.Single(session1.OpenQuestions);

        // Closing the chat clears the unanswered question and the queued request.
        session1.Close();
        Assert.Empty(session1.OpenQuestions);
        Assert.Empty(session1.QueuedRequests);

        // Reopening starts nothing until the creator presses Resume.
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
        var session2 = new AgentChatSession(reopened, FixtureLoader.SharedRoot, connector2, "fixture");
        Assert.True(session2.NeedsResume);
        Assert.False(session2.IsRunning);
        Assert.Empty(session2.OpenQuestions);
        session2.ResumeQueued();
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Single(session2.RunningTurns);
        release.SetResult();
        await session2.WaitUntilIdleAsync(Cancellation);
        Assert.Empty(session2.QueuedRequests);
    }

    [Fact]
    public async Task APlanCheckThatReturnsAfterTheThreadNeedsApprovalStartsNothing()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = new List<string>();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            lock (calls) calls.Add(request.Instruction);
            return Task.FromResult(new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null));
        })
        {
            StatusProbe = async (callIndex, ct) =>
            {
                if (callIndex == 1)
                {
                    entered.TrySetResult();
                    await release.Task.WaitAsync(ct);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        // Clip two's check parks while it reads the connector; clip one's check then finds key billing and holds the thread.
        var slow = session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(fixture["clip2"]!.GetValue<string>())), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        connector.AuthMethod = "api_key";
        await session.SendAsync(new("Plan clip one", [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>())), Cancellation)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (session.ApprovalBanner is null && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.NotNull(session.ApprovalBanner);

        // Clip two's check comes back with plan billing before Allow, say after a CLI sign-in change: nothing starts.
        connector.AuthMethod = "plan";
        release.TrySetResult();
        await slow.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        lock (calls) Assert.Empty(calls);
        Assert.Equal(["Plan clip one", "Tighten clip two"], session.QueuedRequests.Select(item => item.Request.Text).Order(StringComparer.Ordinal));
        Assert.NotNull(session.ApprovalBanner);
        session.Close();
    }

    [Fact]
    public async Task AQueuedRequestWhoseRunningRowCantBeSavedIsRefusedNotSent()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        AgentTurn Queued(string text) => new("waiting", AgentTurnKind.Agent, at,
            new(text, [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>())), "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], []);
        // The saved queued row fits with 64 bytes to spare; as a running row under a longer model name it doesn't.
        var room = AgentThreadWire.MaxBytes - 64 - AgentThreadWire.Size(new AgentThread($"agent-{project.Id}", AgentMode.Propose, [Queued("Tighten clip one. ")]));
        var text = "Tighten clip one. " + new string('x', room);
        project = project with { AgentThread = new($"agent-{project.Id}", AgentMode.Propose, [Queued(text)]) };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) =>
            Task.FromResult(new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null)));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, new string('m', 200));
        Assert.True(session.NeedsResume);
        session.ResumeQueued();
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Empty(connector.Requests);
        var refused = session.TakeRefusedRequests();
        Assert.Equal([AgentChatSession.ChatFullReason], refused.Select(item => item.Reason));
        Assert.Equal([text], refused.Select(item => item.Request.Text));
        Assert.Empty(session.QueuedRequests);
        Assert.DoesNotContain(session.Project.AgentThread?.Turns ?? [], turn => turn.State is AgentTurnState.Running or AgentTurnState.Queued);
        session.Close();
    }

    [Fact]
    public async Task ATurnWhoseFinalSaveDoesntFitLeavesNoRowRunning()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var request = new AgentRequest("Tighten clip one", [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>()));
        AgentTurn Filler(string text) => new("filler", AgentTurnKind.Agent, at, new(text, [], null), "claude-code", "fixture", "Done", [],
            AgentTurnState.Kept, [], [], []) { CompletedAt = at };
        var reservation = new AgentTurn("turn-1", AgentTurnKind.Agent, at, request, "claude-code", "fixture", "", [], AgentTurnState.Running, [], [], []);
        // The new request's running row fits with 200 bytes to spare; its 500-character summary doesn't.
        var room = AgentThreadWire.MaxBytes - 200 - AgentThreadWire.Size(new AgentThread($"agent-{project.Id}", AgentMode.Propose, [Filler("Earlier request. "), reservation]));
        project = project with { AgentThread = new($"agent-{project.Id}", AgentMode.Propose, [Filler("Earlier request. " + new string('x', room))]) };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(new RawCompletion(null,
            Reply(string.Concat(Enumerable.Repeat("Trimmed. ", 55)), true), model, new StopKind.Complete(), null, null)));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(request, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Single(connector.Requests);
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Running);
        Assert.Equal("filler", session.Project.AgentThread.Turns[0].Id);
        Assert.IsType<AgentChatSession.SessionStatus.Failed>(session.Status);
        session.Close();
    }

    [Fact]
    public async Task CancellingDuringCliAuthProbePreflightMarksStopped()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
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

        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var running = session.SendAsync(new("Work on Clip 1", [], AgentAim.Clip(clip1)), Cancellation);
        await enteredProbe.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.True(session.IsRunning);

        session.Stop();
        await running.WaitAsync(TimeSpan.FromSeconds(3), Cancellation);
        Assert.False(session.IsRunning);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);

        // The stopped request stays saved behind Run on (#112); a later request joins it, and Run on runs both in order.
        Assert.True(session.NeedsResume);
        await session.SendAsync(new("Follow up on Clip 1", [], AgentAim.Clip(clip1)), Cancellation);
        Assert.Equal(["Work on Clip 1", "Follow up on Clip 1"], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(["Work on Clip 1", "Follow up on Clip 1"], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued);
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

    private static TwoClipRig GatedTwoClipRig()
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
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        return new(session, fixture["clip1"]!.GetValue<string>(), fixture["clip2"]!.GetValue<string>(), calls, enteredFirst, releaseFirst, enteredSecond);
    }

    /// <summary>#110's card acts on one change while another clip's turn runs, and #113's decision stamp and learnings block reach
    /// every request the parallel scheduler builds.</summary>
    [Fact]
    public async Task UndoingOneChangeWhileAnotherClipRunsKeepsBothAndTheNextRequestCarriesTheDecision()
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
        var instructions = new List<string>();
        var enteredClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var enteredFollowUp = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFollowUp = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            lock (instructions) instructions.Add(request.Instruction);
            var current = CurrentMessage(request.Instruction);
            if (current.Contains("Anything else on clip one?", StringComparison.Ordinal))
            {
                enteredFollowUp.TrySetResult();
                await releaseFollowUp.Task.WaitAsync(ct);
            }
            if (current.Contains(req2, StringComparison.Ordinal))
            {
                enteredClip2.TrySetResult();
                await release.Task.WaitAsync(ct);
                return new RawCompletion(null, reply2.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            var reply = current.Contains(req1, StringComparison.Ordinal) ? reply1.DeepClone() : Reply("Nothing else to change.", true);
            return new RawCompletion(null, reply, model, new StopKind.Complete(), null, null);
        });
        var data = Path.Combine(Path.GetTempPath(), $"voxclip-learnings-{Guid.NewGuid():N}");
        Directory.CreateDirectory(data);
        try
        {
            var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture") { Learnings = new VoxClip.Core.Services.Settings.LearningsStore(data) };
            await session.SendAsync(new(req1, [], AgentAim.Clip(clip1)), Cancellation);
            var t1 = session.Project.AgentThread!.Turns[0];
            var change = Assert.Single(t1.Changes);
            var clip2Run = session.SendAsync(new(req2, [], AgentAim.Clip(clip2)), Cancellation);
            await enteredClip2.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

            // The card's Undo on Clip 1's change lands while Clip 2's turn is still running: only Clip 1's work could publish over it.
            Assert.False(session.MayPublishOver(t1.Id, change.Id));
            var decidedAt = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
            var plan = AgentTurns.PlanUndo(session.Project, t1.Id, change.Id);
            session.UpdateProject(AgentTurns.Undo(session.Project, plan, at: decidedAt));
            release.SetResult();
            await clip2Run.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

            var turns = session.Project.AgentThread!.Turns;
            var undone = turns.Single(turn => turn.Id == t1.Id);
            Assert.Equal(AgentReviewState.Undone, undone.ReviewState(undone.Changes[0]));
            Assert.Equal(decidedAt, undone.Changes[0].DecidedAt);
            Assert.DoesNotContain(session.Project.ClipControls, entry => entry.ClipId == clip1);
            var t2 = turns.Single(turn => turn.Request.Text == req2);
            Assert.Equal(AgentTurnState.Pending, t2.State);
            Assert.Single(t2.Changes);
            Assert.Contains(session.Project.ClipControls, entry => entry.ClipId == clip2);

            var followUp = session.SendAsync(new("Anything else on clip one?", [], AgentAim.Clip(clip1)), Cancellation);
            await enteredFollowUp.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.True(session.MayPublishOver(t1.Id, change.Id));
            releaseFollowUp.SetResult();
            await followUp.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            string[] sent;
            lock (instructions) sent = [.. instructions];
            Assert.Equal(3, sent.Length);
            var blocks = sent.Select(LearningsBlock).ToArray();
            Assert.All(blocks, block => Assert.NotNull(block));
            Assert.Contains(blocks[^1]!["decisions"]!.AsArray(), item => item?["changeId"]?.GetValue<string>() == change.Id);
        }
        finally { Directory.Delete(data, true); }
    }

    /// <summary>An edit sent from Notes while its clip has an open question never answers it (#102). r16: a question ends its
    /// turn (#114), so the edit starts at once as its own request, carries no question, and closes the question.</summary>
    [Fact]
    public async Task ANotesEditWhileItsClipHasAnOpenQuestionStartsAsItsOwnRequest()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var rig = await ClipOneAskingWhileClipTwoRunsAsync(Cancellation);
        const string note = "At 0:01 in the take: use the lantern payoff.";
        var accepted = 0;
        var refusal = await rig.Session.SendAsync(new(note, [], AgentAim.Clip(clip1)), Cancellation, startsNewTurn: true, onAccepted: () => accepted++)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Null(refusal);
        Assert.Equal(1, accepted);
        var noteTurn = rig.Session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == note);
        Assert.NotEqual(rig.QuestionTurnId, noteTurn.Id);
        Assert.NotEqual(AgentTurnState.Queued, noteTurn.State);
        lock (rig.Instructions)
            Assert.DoesNotContain("You asked:", rig.Instructions.Single(item => CurrentMessage(item).Contains(note, StringComparison.Ordinal)), StringComparison.Ordinal);
        Assert.Empty(rig.Session.OpenQuestions);
        rig.ReleaseClip2.SetResult();
        await rig.Clip2Run.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
    }

    private static JsonNode? LearningsBlock(string instruction)
    {
        const string heading = "SKILLS AND RECENT KEEP AND UNDO DECISIONS (data)\n";
        var at = instruction.IndexOf(heading, StringComparison.Ordinal);
        return at < 0 ? null : JsonNode.Parse(instruction[(at + heading.Length)..].Split('\n')[0]);
    }

    private sealed record AskingRig(AgentChatSession Session, List<string> Instructions, TaskCompletionSource ReleaseClip2,
        Task<string?> Clip2Run, string QuestionTurnId);

    // Clip 1's turn ended with a question while Clip 2's first reply is held at a gate. Every instruction sent is logged.
    private static async Task<AskingRig> ClipOneAskingWhileClipTwoRunsAsync(CancellationToken cancellation)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var instructions = new List<string>();
        var enteredClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var question = new JsonObject { ["text"] = "Should I trim?", ["answers"] = new JsonArray("Yes", "No") };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            lock (instructions) instructions.Add(request.Instruction);
            var current = CurrentMessage(request.Instruction);
            if (current.Contains("Ask about clip one", StringComparison.Ordinal))
                return new RawCompletion(null, Reply("One question first.", false, question: question.DeepClone()), model, new StopKind.Complete(), null, null);
            if (current.Contains("Tighten clip two", StringComparison.Ordinal))
            {
                enteredClip2.TrySetResult();
                await releaseClip2.Task.WaitAsync(ct);
            }
            return new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Ask about clip one", [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>())), cancellation);
        var questionTurnId = Assert.Single(session.OpenQuestions).TurnId;
        var clip2Run = session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(fixture["clip2"]!.GetValue<string>())), cancellation);
        await enteredClip2.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        return new(session, instructions, releaseClip2, clip2Run, questionTurnId);
    }

    [Fact]
    public async Task AnAlreadyCancelledAnswerLeavesTheQuestionOpenAndSendsNothing()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var rig = await ClipOneAskingWhileClipTwoRunsAsync(Cancellation);
        var card = Assert.Single(rig.Session.OpenQuestions).Turn;
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        await rig.Session.SendAsync(new("Yes, trim the pause", [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>())), cancelled.Token, answering: card)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal([rig.QuestionTurnId], rig.Session.OpenQuestions.Select(item => item.TurnId).ToArray());

        rig.ReleaseClip2.SetResult();
        await rig.Clip2Run.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal([rig.QuestionTurnId], rig.Session.OpenQuestions.Select(item => item.TurnId).ToArray());
        lock (rig.Instructions) Assert.DoesNotContain(rig.Instructions, item => item.Contains("Yes, trim the pause", StringComparison.Ordinal));
    }

    [Fact]
    public async Task AnAlreadyCancelledSteerAppendsNothingToTheRunningTurn()
    {
        var rig = await ClipOneAskingWhileClipTwoRunsAsync(Cancellation);
        int calls;
        lock (rig.Instructions) calls = rig.Instructions.Count;
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        Assert.Null(await rig.Session.SteerAsync(new("Also lift the music", [], null), cancelled.Token)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation));

        rig.ReleaseClip2.SetResult();
        await rig.Clip2Run.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        lock (rig.Instructions)
        {
            Assert.DoesNotContain(rig.Instructions, item => item.Contains("Also lift the music", StringComparison.Ordinal));
            Assert.Equal(calls, rig.Instructions.Count);
        }
        Assert.DoesNotContain(rig.Session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Also lift the music");
    }

    private sealed record FullSlotsRig(AgentChatSession Session, List<string> Instructions, TaskCompletionSource Release,
        Task<string?>[] Runs, string QuestionTurnId, string Clip4);

    // Clip 1's turn ended with a question while Clips 2 and 3 are held at their first reply. A question holds no slot
    // (#114), so a Clip 4 request takes the third and is held at the same gate once it reaches the connector.
    private static async Task<FullSlotsRig> ClipOneAskingWhileTwoOtherClipsRunAsync(CancellationToken cancellation)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var instructions = new List<string>();
        var enteredClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var enteredClip3 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var question = new JsonObject { ["text"] = "Should I trim?", ["answers"] = new JsonArray("Yes", "No") };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            lock (instructions) instructions.Add(request.Instruction);
            var current = CurrentMessage(request.Instruction);
            if (current.Contains("Ask about clip one", StringComparison.Ordinal))
            {
                var reply = request.Instruction.Contains("Yes, trim the pause", StringComparison.Ordinal)
                    ? Reply("Done.", true)
                    : Reply("One question first.", false, question: question.DeepClone());
                return new RawCompletion(null, reply, model, new StopKind.Complete(), null, null);
            }
            if (current.Contains("Tighten clip two", StringComparison.Ordinal)) enteredClip2.TrySetResult();
            if (current.Contains("Tighten clip three", StringComparison.Ordinal)) enteredClip3.TrySetResult();
            if (current.Contains("Tighten clip", StringComparison.Ordinal)) await release.Task.WaitAsync(ct);
            return new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Ask about clip one", [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>())), cancellation);
        var questionTurnId = Assert.Single(session.OpenQuestions).TurnId;
        Task<string?>[] runs =
        [
            session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(fixture["clip2"]!.GetValue<string>())), cancellation),
            session.SendAsync(new("Tighten clip three", [], AgentAim.Clip(fixture["clip3"]!.GetValue<string>())), cancellation),
        ];
        await Task.WhenAll(enteredClip2.Task, enteredClip3.Task).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        return new(session, instructions, release, runs, questionTurnId, fixture["clip4"]!.GetValue<string>());
    }

    // The first instruction whose current message is `text`.
    private static int SentIndex(FullSlotsRig rig, string text)
    {
        lock (rig.Instructions) return rig.Instructions.FindIndex(item => CurrentMessage(item).Contains(text, StringComparison.Ordinal));
    }

    // The first instruction that carries the answer anywhere.
    private static int AnswerIndex(FullSlotsRig rig)
    {
        lock (rig.Instructions) return rig.Instructions.FindIndex(item => item.Contains("Yes, trim the pause", StringComparison.Ordinal));
    }

    private static async Task FinishFullSlotsAsync(FullSlotsRig rig, CancellationToken cancellation)
    {
        rig.Release.TrySetResult();
        await Task.WhenAll(rig.Runs).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await rig.Session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
    }

    /// <summary>r16: a question ends its turn (#114), so it holds no slot: with two other clips running, a fourth starts at
    /// once.</summary>
    [Fact]
    public async Task AQuestionHoldsNoSlotSoAFourthClipStartsAtOnce()
    {
        var rig = await ClipOneAskingWhileTwoOtherClipsRunAsync(Cancellation);
        Assert.Null(await rig.Session.SendAsync(new("Tighten clip four", [], AgentAim.Clip(rig.Clip4)), Cancellation)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation));
        await WaitUntilAsync(() => SentIndex(rig, "Tighten clip four") >= 0, Cancellation);
        Assert.Empty(rig.Session.QueuedRequests);
        Assert.Equal([rig.QuestionTurnId], rig.Session.OpenQuestions.Select(item => item.TurnId).ToArray());

        await FinishFullSlotsAsync(rig, Cancellation);
        Assert.Equal([rig.QuestionTurnId], rig.Session.OpenQuestions.Select(item => item.TurnId).ToArray());
    }

    /// <summary>r16 (decision 1): an answer is an ordinary request. With every slot busy it waits in the queue with its
    /// question, and goes out carrying "You asked:" once a slot frees.</summary>
    [Fact]
    public async Task AnAnswerWaitingBehindBusySlotsGoesOutWithItsQuestion()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var rig = await ClipOneAskingWhileTwoOtherClipsRunAsync(Cancellation);
        var card = Assert.Single(rig.Session.OpenQuestions).Turn;
        await rig.Session.SendAsync(new("Tighten clip four", [], AgentAim.Clip(rig.Clip4)), Cancellation)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await WaitUntilAsync(() => SentIndex(rig, "Tighten clip four") >= 0, Cancellation);
        Assert.Null(await rig.Session.SendAsync(new("Yes, trim the pause", [], AgentAim.Clip(clip1)), Cancellation, answering: card)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation));
        Assert.Equal(["Yes, trim the pause"], rig.Session.QueuedRequests.Select(item => item.Request.Text).ToArray());
        Assert.True(rig.Session.IsAnswerWaiting(card));
        Assert.Equal([rig.QuestionTurnId], rig.Session.OpenQuestions.Select(item => item.TurnId).ToArray());
        Assert.Equal(-1, AnswerIndex(rig));

        await FinishFullSlotsAsync(rig, Cancellation);
        // The idle wait can return while the promoted answer is between its check and its admission (Windows only; see
        // out/112.md), so wait for the answer itself, then for its run.
        await WaitUntilAsync(() => AnswerIndex(rig) >= 0, Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var answered = AnswerIndex(rig);
        Assert.NotEqual(-1, answered);
        lock (rig.Instructions)
            Assert.Contains("You asked: \u201CShould I trim?\u201D My answer: Yes, trim the pause", rig.Instructions[answered], StringComparison.Ordinal);
        Assert.Empty(rig.Session.OpenQuestions);
        var turns = rig.Session.Project.AgentThread!.Turns;
        Assert.Equal(AgentTurnState.Kept, turns.Single(turn => turn.Request.Text == "Yes, trim the pause").State);
        Assert.Equal(AgentTurnState.Kept, turns.Single(turn => turn.Request.Text == "Tighten clip four").State);
    }

    [Fact]
    public async Task ACancelledAnswerIsIgnoredWhileEverySlotIsBusy()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var rig = await ClipOneAskingWhileTwoOtherClipsRunAsync(Cancellation);
        var card = Assert.Single(rig.Session.OpenQuestions).Turn;
        await rig.Session.SendAsync(new("Tighten clip four", [], AgentAim.Clip(rig.Clip4)), Cancellation)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await WaitUntilAsync(() => SentIndex(rig, "Tighten clip four") >= 0, Cancellation);
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        await rig.Session.SendAsync(new("Yes, trim the pause", [], AgentAim.Clip(clip1)), cancelled.Token, answering: card)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal([rig.QuestionTurnId], rig.Session.OpenQuestions.Select(item => item.TurnId).ToArray());
        Assert.Empty(rig.Session.QueuedRequests);

        await FinishFullSlotsAsync(rig, Cancellation);
        Assert.Equal([rig.QuestionTurnId], rig.Session.OpenQuestions.Select(item => item.TurnId).ToArray());
        Assert.Equal(-1, AnswerIndex(rig));
    }

    // Parks the next connector check after Arm() until Release completes.
    private sealed class StatusGate
    {
        private int armed;
        internal TaskCompletionSource Entered { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal TaskCompletionSource Release { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal void Arm() => Interlocked.Exchange(ref armed, 1);
        internal async Task<ConnectorStatus> CheckAsync(CancellationToken ct)
        {
            if (Interlocked.Exchange(ref armed, 0) == 1)
            {
                Entered.TrySetResult();
                await Release.Task.WaitAsync(ct);
            }
            return new ConnectorStatus.Ready();
        }
    }

    private sealed record FullChatRig(AgentChatSession Session, ScriptedConnector Connector, List<string> Calls, string StoppedId,
        string KeptId, string Clip3, TaskCompletionSource Clip3Entered);

    // 198 pending rows, then Clip 1 stops at its one-step limit (resumable) and Clip 2, sent beside it, finishes: the chat is
    // full and Clip 1's stopped row is the oldest row it can evict.
    private static async Task<FullChatRig> FullChatWithAResumableStopAsync(StatusGate gate, CancellationToken cancellation)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var earlier = Enumerable.Range(1, 198).Select(index => new AgentTurn($"t{index}", AgentTurnKind.Agent, at, new($"Earlier request {index}", []),
            "claude-code", "fixture", "", [], AgentTurnState.Pending, [], [], [])).ToArray();
        project = project with { AgentThread = new AgentThread($"agent-{project.Id}", AgentMode.Propose, earlier) };
        var calls = new List<string>();
        var clip3Entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var planned = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip2Sent = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, ct) =>
        {
            var current = CurrentMessage(request.Instruction);
            lock (calls) calls.Add(current);
            if (current.Contains("Plan clip one", StringComparison.Ordinal))
            {
                planned.TrySetResult();
                await clip2Sent.Task.WaitAsync(ct);
                return new RawCompletion(null, Reply("Planning.", false), model, new StopKind.Complete(), null, null);
            }
            if (current.Contains("Trim clip three", StringComparison.Ordinal)) clip3Entered.TrySetResult();
            return new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null);
        })
        {
            StatusProbe = (_, ct) => gate.CheckAsync(ct)
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        var planning = session.SendAsync(new("Plan clip one", [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>())), cancellation);
        await planned.Task.WaitAsync(Limit, cancellation);
        await session.SendAsync(new("Tighten clip two", [], AgentAim.Clip(fixture["clip2"]!.GetValue<string>())), cancellation).WaitAsync(Limit, cancellation);
        clip2Sent.SetResult();
        await planning.WaitAsync(Limit, cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(Limit, cancellation);
        Assert.True(session.OffersContinue);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(200, turns.Count);
        var stopped = turns.Single(turn => turn.Request.Text == "Plan clip one");
        Assert.Equal(AgentTurnState.Stopped, stopped.State);
        var kept = turns.Single(turn => turn.Request.Text == "Tighten clip two");
        return new(session, connector, calls, stopped.Id, kept.Id, fixture["clip3"]!.GetValue<string>(), clip3Entered);
    }

    [Fact]
    public async Task ResumePinsItsRowWhileAnotherClipFillsTheChat()
    {
        var gate = new StatusGate();
        var rig = await FullChatWithAResumableStopAsync(gate, Cancellation);

        gate.Arm();
        var resuming = rig.Session.ResumeAsync(ct: Cancellation);
        await gate.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        // Another clip's new row fills the chat while Resume still checks its connector.
        await rig.Session.SendAsync(new("Trim clip three", [], AgentAim.Clip(rig.Clip3)), Cancellation);
        await rig.Clip3Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var ids = rig.Session.Project.AgentThread!.Turns.Select(turn => turn.Id).ToArray();
        Assert.Contains(rig.StoppedId, ids);
        Assert.DoesNotContain(rig.KeptId, ids);

        gate.Release.SetResult();
        await resuming.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var turns = rig.Session.Project.AgentThread!.Turns;
        Assert.Single(turns, turn => turn.Id == rig.StoppedId);
        Assert.Single(turns, turn => turn.Request.Text == "Plan clip one");
        lock (rig.Calls) Assert.Equal(2, rig.Calls.Count(call => call.Contains("Plan clip one", StringComparison.Ordinal)));
    }

    [Fact]
    public async Task AStoppedTurnWhoseRowLeftTheHistoryIsRefusedOnResume()
    {
        var rig = await FullChatWithAResumableStopAsync(new StatusGate(), Cancellation);
        // The CLI now bills a key, so Resume's check stops at the spending approval: the turn stays stopped and resumable,
        // and nothing is queued or saved for it.
        rig.Connector.AuthMethod = "api_key";
        await rig.Session.ResumeAsync(ct: Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(rig.Session.Status).Approval;
        Assert.Empty(rig.Session.QueuedRequests);
        // A request sent while the banner shows is saved as queued, and its row evicts the stopped one.
        Assert.Null(await rig.Session.SendAsync(new("Trim clip three", [], AgentAim.Clip(rig.Clip3)), Cancellation));
        Assert.DoesNotContain(rig.Session.Project.AgentThread!.Turns, turn => turn.Id == rig.StoppedId);

        // Allow resumes the turn its check stopped, but its row is gone, so Allow refuses it as a stale Resume and runs the
        // queue; nothing is left for a later Resume.
        await rig.Session.RespondAsync(approval, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var refused = rig.Session.TakeRefusedRequests();
        Assert.Equal(["Plan clip one"], refused.Select(item => item.Request.Text));
        Assert.Equal([AgentChatSession.StaleResumeReason], refused.Select(item => item.Reason));
        await rig.Session.ResumeAsync(ct: Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var turns = rig.Session.Project.AgentThread!.Turns;
        Assert.DoesNotContain(turns, turn => turn.Id == rig.StoppedId || turn.Request.Text == "Plan clip one");
        lock (rig.Calls) Assert.Equal(1, rig.Calls.Count(call => call.Contains("Plan clip one", StringComparison.Ordinal)));
        Assert.Contains(turns, turn => turn.Request.Text == "Trim clip three" && turn.State == AgentTurnState.Kept);
        Assert.Empty(rig.Session.TakeRefusedRequests());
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
    public async Task NotNowKeepsEveryWaitingRequestAndRunOnChecksThemAgain()
    {
        var rig = await ApprovalPendingWhenClipOneFinishesAsync(Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(rig.Session.Status);
        await rig.Session.RespondAsync(approval.Approval, false, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        // Not Now closes the banner and drops nothing: both requests wait, saved and in the order they were sent, for Run on.
        Assert.Equal(["Clip one follow-up", "Tighten clip two"], rig.Session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(rig.Session.NeedsResume);
        Assert.Equal(["Clip one follow-up", "Tighten clip two"], rig.Session.Project.AgentThread!.Turns
            .Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text).Order(StringComparer.Ordinal));
        Assert.IsNotType<AgentChatSession.SessionStatus.ApprovalRequired>(rig.Session.Status);
        Assert.False(rig.Session.IsRunning);
        lock (rig.Calls) Assert.Single(rig.Calls);

        // Not Now ended the hold (#112): Run on starts the saved queue, whose check asks again, and Allow runs it.
        rig.Session.ResumeQueued();
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var again = Assert.IsType<AgentChatApproval>(rig.Session.ApprovalBanner);
        await rig.Session.RespondAsync(again, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await rig.Session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var turns = rig.Session.Project.AgentThread!.Turns;
        Assert.Contains(turns, turn => turn.Request.Text == "Clip one follow-up" && turn.State == AgentTurnState.Kept);
        Assert.Contains(turns, turn => turn.Request.Text == "Tighten clip two" && turn.State == AgentTurnState.Kept);
        Assert.Empty(rig.Session.QueuedRequests);
        lock (rig.Calls) Assert.Equal(3, rig.Calls.Count);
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
        var rig = GatedTwoClipRig();
        // The caller cancels after Clip 2 was accepted, while its start is still being gated.
        var starts = 0;
        rig.Session.BeforeStartAsync = _ =>
        {
            if (Interlocked.Increment(ref starts) == 2) cancelDuringSubmit.Cancel();
            return Task.CompletedTask;
        };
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

    [Fact]
    public async Task OverlappingChecksWaitForOneThreadApprovalAndNotNowDropsNeither()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var firstChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = new List<string>();
        var connector = new ScriptedConnector(ConnectorId.Anthropic, (request, model, ct) =>
        {
            lock (calls) calls.Add(CurrentMessage(request.Instruction));
            return Task.FromResult(new RawCompletion(null, Reply("Done.", true), model, new StopKind.Complete(), null, null));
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
        // The second check returns while the banner is open: it waits for the same approval.
        releaseSecond.SetResult();
        await WaitUntilAsync(() => !session.IsRunning, Cancellation);
        Assert.Equal(["Tighten clip one", "Tighten clip two"],
            session.QueuedRequests.Select(item => item.Request.Text).Order(StringComparer.Ordinal).ToArray());

        await session.RespondAsync(approval.Approval, false, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(["Tighten clip one", "Tighten clip two"],
            session.QueuedRequests.Select(item => item.Request.Text).Order(StringComparer.Ordinal).ToArray());
        Assert.Equal(["Tighten clip one", "Tighten clip two"], session.Project.AgentThread!.Turns
            .Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text).Order(StringComparer.Ordinal).ToArray());
        lock (calls) Assert.Empty(calls);

        // Not Now ended the hold (#112): Run on starts the saved queue, whose check asks again, and Allow runs both.
        Assert.True(session.NeedsResume);
        session.ResumeQueued();
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var again = Assert.IsType<AgentChatApproval>(session.ApprovalBanner);
        await session.RespondAsync(again, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(["Tighten clip one", "Tighten clip two"], session.Project.AgentThread!.Turns
            .Where(turn => turn.State == AgentTurnState.Kept).Select(turn => turn.Request.Text).Order(StringComparer.Ordinal).ToArray());
        lock (calls) Assert.Equal(2, calls.Count);
    }

    /// <summary>r16: an answer is an ordinary request (#114). Typed while the thread needs approval, it waits as a queued row
    /// with its question, and after Allow it goes out carrying "You asked:". The question stays open until then.</summary>
    [Fact]
    public async Task AnAnswerTypedWhileTheThreadNeedsApprovalGoesOutAfterAllowWithItsQuestion()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip3 = fixture["clip3"]!.GetValue<string>();
        var instructions = new List<string>();
        var question = new JsonObject { ["text"] = "Should I trim?", ["answers"] = new JsonArray("Yes", "No") };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, ct) =>
        {
            lock (instructions) instructions.Add(request.Instruction);
            var reply = request.Instruction.Contains("Yes, trim the pause", StringComparison.Ordinal) ||
                CurrentMessage(request.Instruction).Contains("Tighten clip one", StringComparison.Ordinal)
                ? Reply("Trimmed.", true)
                : Reply("One question first.", false, question: question.DeepClone());
            return Task.FromResult(new RawCompletion(null, reply, model, new StopKind.Complete(), null, null));
        })
        { AuthMethod = "plan" };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        // Clip 3 asks on a CLI seat; then the seat becomes an API key and Clip 1's check finds metered billing.
        await session.SendAsync(new("Ask about clip three", [], AgentAim.Clip(clip3)), Cancellation);
        var questionTurnId = Assert.Single(session.OpenQuestions).TurnId;
        connector.AuthMethod = "api_key";
        await session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);

        // Even back on the plan, nothing is sent until Allow: the answer waits behind the hold and the question stays open.
        connector.AuthMethod = "plan";
        var card = Assert.Single(session.OpenQuestions).Turn;
        Assert.Null(await session.SendAsync(new("Yes, trim the pause", [], AgentAim.Clip(clip3)), Cancellation, answering: card)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation));
        Assert.Equal(questionTurnId, Assert.Single(session.OpenQuestions).TurnId);
        Assert.True(session.IsAnswerWaiting(card));
        lock (instructions) Assert.DoesNotContain(instructions, item => item.Contains("Yes, trim the pause", StringComparison.Ordinal));
        Assert.Equal(["Tighten clip one", "Yes, trim the pause"], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);

        // Allow runs the queue; the answer carries its question.
        await session.RespondAsync(approval.Approval, true, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        lock (instructions)
            Assert.Contains(instructions, item => item.Contains("You asked: \u201CShould I trim?\u201D My answer: Yes, trim the pause", StringComparison.Ordinal));
        Assert.Empty(session.OpenQuestions);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Contains(turns, turn => turn.Request.Text == "Tighten clip one" && turn.State == AgentTurnState.Kept);
        Assert.Contains(turns, turn => turn.Request.Text == "Yes, trim the pause" && turn.State == AgentTurnState.Kept);
    }

    [Fact]
    public async Task ALearningReceiptSkipsTheQueuedRowAndCountsAfterItsRemovalAndReopening()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var question = new JsonObject { ["text"] = "Should I trim?", ["answers"] = new JsonArray("Yes", "No") };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, ct) =>
            Task.FromResult(new RawCompletion(null, Reply("One question first.", false, question: question.DeepClone()), model,
                new StopKind.Complete(), null, null))) { AuthMethod = "plan" };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        // Clip 1 asks a question; a new request for Clip 1 then waits on metered billing (r16: a question holds nothing,
        // #114), so the last row is a removable request.
        await session.SendAsync(new("Ask about clip one", [], AgentAim.Clip(clip1)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Single(session.OpenQuestions);
        connector.AuthMethod = "api_key";
        await session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation, startsNewTurn: true)
            .WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var queued = Assert.Single(session.QueuedRequests);
        Assert.Equal(AgentTurnState.Queued, session.Project.AgentThread!.Turns[^1].State);

        // A priced learning whose source turn aged out of the history is approved: its receipt goes on a history row.
        var charged = AgentOffers.RecordCharge(session.Project, "aged-out", "Learning for Tighten", 0.05m, DateTimeOffset.UnixEpoch);
        Assert.Empty(charged.AgentThread!.Turns[^1].Events);
        session.UpdateProject(charged);

        Assert.True(session.RemoveQueued(queued.Id));
        var reopened = AgentTurns.RecoveringAfterRelaunch(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project)));
        Assert.Equal(0.05m, AgentOffers.Spent(reopened));
        session.Close();
    }

    [Fact]
    public void WithNoHistoryRowALearningReceiptGetsItsOwnKeptRow()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var queued = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Tighten clip one", []), "claude-code", "fixture",
            "", [], AgentTurnState.Queued, [], [], []);
        project = project with { AgentThread = new AgentThread($"agent-{project.Id}", AgentMode.Propose, [queued]) };
        var charged = AgentOffers.RecordCharge(project, "aged-out", "Learning for Tighten", 0.05m, DateTimeOffset.UnixEpoch.AddSeconds(100));
        var turns = charged.AgentThread!.Turns;
        Assert.Equal([AgentTurnState.Kept, AgentTurnState.Queued], turns.Select(turn => turn.State));
        Assert.Equal(AgentTurnKind.Run, turns[0].Kind);
        Assert.Equal("Learning for Tighten", turns[0].Request.Text);
        charged = AgentTurns.RemoveQueued(charged, "t1");
        var reopened = AgentTurns.RecoveringAfterRelaunch(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(charged)));
        Assert.Equal(0.05m, AgentOffers.Spent(reopened));
        // A receipt a queued row still holds from an earlier version moves to the history when the row is removed.
        var earlier = new AgentTurn("t0", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Earlier", []), "claude-code", "fixture",
            "", [], AgentTurnState.Kept, [], [], []);
        var receipt = new AgentEvent(AgentEventKind.Bought, "Bought: Learning for Tighten · $0.05", "aged-out", DateTimeOffset.UnixEpoch);
        var legacy = project with { AgentThread = project.AgentThread! with { Turns = [earlier, queued with { Events = [receipt] }] } };
        var removed = AgentTurns.RemoveQueued(legacy, "t1");
        Assert.Equal(["t0"], removed.AgentThread!.Turns.Select(turn => turn.Id));
        Assert.Equal(0.05m, AgentOffers.Spent(removed));
    }

    /// <summary>r16 (decision 1): Stop during an answer's check holds the answer behind Run on with its question. The
    /// question stays open, nothing is sent or quoted, and Run on sends the answer carrying "You asked:".</summary>
    [Fact]
    public async Task AStopDuringAnAnswersCheckHoldsTheAnswerWithItsQuestion()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip3 = fixture["clip3"]!.GetValue<string>();
        var gate = new StatusGate();
        var instructions = new List<string>();
        var question = new JsonObject { ["text"] = "Should I trim?", ["answers"] = new JsonArray("Yes", "No") };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, ct) =>
        {
            lock (instructions) instructions.Add(request.Instruction);
            return Task.FromResult(new RawCompletion(null, Reply("One question first.", false, question: question.DeepClone()), model,
                new StopKind.Complete(), null, null));
        })
        {
            AuthMethod = "plan",
            StatusProbe = (_, ct) => gate.CheckAsync(ct)
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Ask about clip three", [], AgentAim.Clip(clip3)), Cancellation);
        var card = Assert.Single(session.OpenQuestions).Turn;
        gate.Arm();
        var answering = session.SendAsync(new("Yes, trim the pause", [], AgentAim.Clip(clip3)), Cancellation, answering: card);
        await gate.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        session.Stop();
        gate.Release.SetResult();
        await answering.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Equal(card, Assert.Single(session.OpenQuestions).Turn);
        Assert.False(session.IsRunning);
        Assert.False(session.IsBusy);
        Assert.True(session.IsAnswerWaiting(card));
        Assert.True(session.NeedsResume);
        Assert.Empty(session.TakeRefusedRequests());
        lock (instructions) Assert.DoesNotContain(instructions, item => item.Contains("Yes, trim the pause", StringComparison.Ordinal));

        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        lock (instructions)
            Assert.Contains(instructions, item => item.Contains("You asked: \u201CShould I trim?\u201D My answer: Yes, trim the pause", StringComparison.Ordinal));
        Assert.DoesNotContain(session.OpenQuestions, open => open.Turn == card);
    }

    [Fact]
    public async Task AFullChatRefusesANewRequestOnItsOwnLineEvenWithAFreeSlot()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var earlier = Enumerable.Range(1, 200).Select(index => new AgentTurn($"t{index}", AgentTurnKind.Agent, at, new($"Earlier request {index}", []),
            "ollama", "fixture", "", [], AgentTurnState.Pending, [], [], [])).ToArray();
        project = project with { AgentThread = new AgentThread($"agent-{project.Id}", AgentMode.Propose, earlier) };
        var connector = new ScriptedConnector([Reply("Done.", true)], ConnectorId.Ollama, authMethod: null);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var request = new AgentRequest("Tighten clip one", [], AgentAim.Clip(clip1));

        await session.SendAsync(request, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var refused = Assert.Single(session.TakeRefusedRequests());
        Assert.Equal(request, refused.Request);
        Assert.Equal(AgentChatSession.ChatFullReason, refused.Reason);
        Assert.Empty(connector.Requests);
        Assert.Equal(200, session.Project.AgentThread!.Turns.Count);
        Assert.IsNotType<AgentChatSession.SessionStatus.Failed>(session.Status);
    }

    [Fact]
    public async Task AnApprovalBlockerReturnedBehindASaveWaitsAndOneAllowRunsEverything()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip3 = fixture["clip3"]!.GetValue<string>();
        var clip4 = fixture["clip4"]!.GetValue<string>();
        var two = fixture["twoClips"]!;
        var holderChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseHolderCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var laterChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseLaterCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var saveEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var releaseSave = new ManualResetEventSlim();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, ct) =>
        {
            var reply = CurrentMessage(request.Instruction).Contains("Tighten clip one", StringComparison.Ordinal)
                ? Reply(two["clip1Say"]!.GetValue<string>(), true, [two["clip1Proposal"]!.DeepClone()])
                : Reply("Done.", true);
            return Task.FromResult(new RawCompletion(null, reply, model, new StopKind.Complete(), null, null));
        })
        {
            AuthMethod = "plan",
            StatusProbe = async (callIndex, ct) =>
            {
                if (callIndex == 1)
                {
                    holderChecking.TrySetResult();
                    await releaseHolderCheck.Task.WaitAsync(ct);
                }
                if (callIndex == 2)
                {
                    laterChecking.TrySetResult();
                    await releaseLaterCheck.Task.WaitAsync(ct);
                }
                return new ConnectorStatus.Ready();
            }
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        session.SaveProposal = next =>
        {
            saveEntered.TrySetResult();
            releaseSave.Wait(TimeSpan.FromSeconds(5));
            return next;
        };

        // Clip 1 will hold the commit gate while it saves its proposal; Clip 4's check returns during that save.
        var holder = session.SendAsync(new("Tighten clip one", [], AgentAim.Clip(clip1)), Cancellation);
        await holderChecking.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var later = session.SendAsync(new("Tighten clip four", [], AgentAim.Clip(clip4)), Cancellation);
        await laterChecking.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        // Clip 1's plan check returns before the thread needs approval, so it starts and saves its proposal.
        releaseHolderCheck.SetResult();
        await saveEntered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        connector.AuthMethod = "api_key";
        releaseLaterCheck.SetResult();
        // Clip 4's check returns its approval blocker behind the save. Once the save finishes, it waits for the thread's
        // approval like every other request: observed, not timed.
        releaseSave.Set();
        await WaitUntilAsync(() => session.QueuedRequests.Any(item => item.Request.Text == "Tighten clip four") &&
            session.NeededApproval is not null && !session.IsRunning, Cancellation);
        Assert.Contains(session.QueuedRequests, item => item.Request.Text == "Tighten clip four");
        // A request sent while the thread needs approval waits too, and one Allow runs both.
        await session.SendAsync(new("Tighten clip three", [], AgentAim.Clip(clip3)), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Contains(session.QueuedRequests, item => item.Request.Text == "Tighten clip three");
        var approval = Assert.IsType<AgentChatApproval>(session.NeededApproval);
        var allowing = session.RespondAsync(approval, true, Cancellation);
        await Task.WhenAll(holder, later, allowing).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.IsNotType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Contains(turns, turn => turn.Request.Text == "Tighten clip four" && turn.State == AgentTurnState.Kept);
        Assert.Contains(turns, turn => turn.Request.Text == "Tighten clip three" && turn.State == AgentTurnState.Kept);
    }

    [Fact]
    public async Task ASteerMovesTheRunOntoTheClipItAimsAt()
    {
        var ct = Cancellation;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var clip3 = fixture["clip3"]!.GetValue<string>();
        var proposal = fixture["twoClips"]!["clip2Proposal"]!;
        var say = fixture["twoClips"]!["clip2Say"]!.GetValue<string>();
        const string running = "Speed up Clip 1.";
        const string steer = "Warm the second clip.";
        const string queued = "Tighten clip one next.";
        const string behind = "Add a title on clip two.";
        const string other = "Leave clip three alone.";
        var step1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var step2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var otherIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var queuedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseStep1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseStep2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseOther = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentMessage(request.Instruction);
            JsonNode body;
            if (message.Contains(running, StringComparison.Ordinal) && request.Instruction.Contains(steer, StringComparison.Ordinal))
            {
                step2.TrySetResult();
                await releaseStep2.Task.WaitAsync(token);
                body = Reply(say, true, [proposal]);
            }
            else if (message.Contains(running, StringComparison.Ordinal))
            {
                step1.TrySetResult();
                await releaseStep1.Task.WaitAsync(token);
                body = Reply("Reading.", false);
            }
            else if (message.Contains(other, StringComparison.Ordinal))
            {
                otherIn.TrySetResult();
                await releaseOther.Task.WaitAsync(token);
                body = Reply("Left it.");
            }
            else
            {
                if (message.Contains(queued, StringComparison.Ordinal)) queuedIn.TrySetResult();
                body = Reply("Done.");
            }
            return new RawCompletion(null, body.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 4);
        var third = session.SendAsync(new(other, [], AgentAim.Clip(clip3)), ct);
        await otherIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        var first = session.SendAsync(new(running, [], AgentAim.Clip(clip1)), ct);
        await step1.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        var queuedSend = session.SendAsync(new(queued, [], AgentAim.Clip(clip1)), ct);
        Assert.Null(await session.SteerAsync(new(steer, [], AgentAim.Clip(clip2)), ct));
        releaseStep1.TrySetResult();
        await queuedIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await step2.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        var beside = session.SendAsync(new(behind, [], AgentAim.Clip(clip2)), ct);
        await Task.Delay(150, ct);
        Assert.DoesNotContain(connector.Requests, request => CurrentMessage(request.Instruction).Contains(behind, StringComparison.Ordinal));
        releaseStep2.TrySetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(10), ct);
        releaseOther.TrySetResult();
        await Task.WhenAll(third, queuedSend, beside).WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var turn = Assert.Single(session.Project.AgentThread!.Turns, item => item.Request.Text == running);
        Assert.NotEmpty(turn.Changes);
    }

    [Fact]
    public async Task ASteerWaitsForTheClipItAimsAt()
    {
        var ct = Cancellation;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var proposal = fixture["twoClips"]!["clip2Proposal"]!;
        var say = fixture["twoClips"]!["clip2Say"]!.GetValue<string>();
        const string running = "Speed up Clip 1.";
        const string owner = "Warm up Clip 2.";
        const string steer = "Follow onto clip two.";
        const string queued = "Title clip two after.";
        var step1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var ownerIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var step2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var queuedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseStep1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseOwner = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseStep2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentMessage(request.Instruction);
            JsonNode body;
            if (message.Contains(running, StringComparison.Ordinal) && request.Instruction.Contains(steer, StringComparison.Ordinal))
            {
                step2.TrySetResult();
                await releaseStep2.Task.WaitAsync(token); // Held until the test has looked: its end starts the queued request.
                body = Reply("Followed.");
            }
            else if (message.Contains(running, StringComparison.Ordinal))
            {
                step1.TrySetResult();
                await releaseStep1.Task.WaitAsync(token);
                body = Reply("Reading.", false);
            }
            else if (message.Contains(owner, StringComparison.Ordinal))
            {
                ownerIn.TrySetResult();
                await releaseOwner.Task.WaitAsync(token);
                body = Reply(say, true, [proposal]);
            }
            else
            {
                if (message.Contains(queued, StringComparison.Ordinal)) queuedIn.TrySetResult();
                body = Reply("Done.");
            }
            return new RawCompletion(null, body.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 4);
        var first = session.SendAsync(new(running, [], AgentAim.Clip(clip1)), ct);
        await step1.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(await session.SteerAsync(new(steer, [], AgentAim.Clip(clip2)), ct));
        var second = session.SendAsync(new(owner, [], AgentAim.Clip(clip2)), ct);
        await ownerIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        var queuedSend = session.SendAsync(new(queued, [], AgentAim.Clip(clip2)), ct);
        releaseStep1.TrySetResult();
        await Task.Delay(200, ct);
        Assert.Single(connector.Requests, request => CurrentMessage(request.Instruction).Contains(running, StringComparison.Ordinal));
        releaseOwner.TrySetResult();
        await step2.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        var followed = connector.Requests.Last(request => CurrentMessage(request.Instruction).Contains(running, StringComparison.Ordinal));
        Assert.Contains(say, followed.Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => CurrentMessage(request.Instruction).Contains(queued, StringComparison.Ordinal));
        releaseStep2.TrySetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await second.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await queuedIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await queuedSend.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
    }

    /// <summary>Three turns wait in a row: the first for Clip 2, the second for Clip 3. When Clip 3 frees, the second moves
    /// there, and the first takes the clip it left at once, not only when another turn ends (release review B).</summary>
    [Fact]
    public async Task AMoveWakesTheTurnWaitingForTheClipItLeft()
    {
        var ct = Cancellation;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        const string clip3 = "fq-clip-3";
        const string first = "Speed up Clip 1.";
        const string second = "Warm up Clip 2.";
        const string third = "Title Clip 3.";
        const string toTwo = "Follow onto clip two.";
        const string toThree = "Go on with clip three.";
        TaskCompletionSource Gate() => new(TaskCreationOptions.RunContinuationsAsynchronously);
        var (firstIn, secondIn, thirdIn, firstMoved, secondMoved) = (Gate(), Gate(), Gate(), Gate(), Gate());
        var (releaseFirst, releaseSecond, releaseThird, releaseMoved) = (Gate(), Gate(), Gate(), Gate());
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentMessage(request.Instruction);
            var body = Reply("Done.");
            if (message.Contains(third, StringComparison.Ordinal))
            {
                thirdIn.TrySetResult();
                await releaseThird.Task.WaitAsync(token);
            }
            else if (message.Contains(first, StringComparison.Ordinal) && request.Instruction.Contains(toTwo, StringComparison.Ordinal))
            {
                firstMoved.TrySetResult();
            }
            else if (message.Contains(second, StringComparison.Ordinal) && request.Instruction.Contains(toThree, StringComparison.Ordinal))
            {
                secondMoved.TrySetResult();
                await releaseMoved.Task.WaitAsync(token);
            }
            else
            {
                var isFirst = message.Contains(first, StringComparison.Ordinal);
                (isFirst ? firstIn : secondIn).TrySetResult();
                await (isFirst ? releaseFirst : releaseSecond).Task.WaitAsync(token);
                body = Reply("Reading.", false);
            }
            return new RawCompletion(null, body.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 4);
        var one = session.SendAsync(new(first, [], AgentAim.Clip(clip1)), ct);
        await firstIn.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Null(await session.SteerAsync(new(toTwo, [], AgentAim.Clip(clip2)), ct));
        var two = session.SendAsync(new(second, [], AgentAim.Clip(clip2)), ct);
        await secondIn.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Null(await session.SteerAsync(new(toThree, [], AgentAim.Clip(clip3)), ct));
        var three = session.SendAsync(new(third, [], AgentAim.Clip(clip3)), ct);
        await thirdIn.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
        releaseFirst.TrySetResult();
        await Task.Delay(200, ct);
        releaseSecond.TrySetResult();
        await Task.Delay(200, ct);
        Assert.Equal(3, connector.Requests.Count);
        releaseThird.TrySetResult();
        await secondMoved.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
        // The second turn's reply is still out, so only its move can have freed Clip 2.
        await firstMoved.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        releaseMoved.TrySetResult();
        await one.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await two.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await three.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Empty(session.TakeRefusedRequests());
        Assert.Equal(5, connector.Requests.Count);
    }

    [Fact]
    public async Task SteeredRunsDoNotWaitOnEachOther()
    {
        var ct = Cancellation;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        const string running = "Speed up Clip 1.";
        const string other = "Warm up Clip 2.";
        const string firstSteer = "Cover the whole project.";
        const string secondSteer = "Cover everything from clip two.";
        var whole = AgentAim.Words("tape", ["w1"]);
        var step1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var otherIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var followed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseStep1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseOther = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentMessage(request.Instruction);
            JsonNode body;
            if (message.Contains(running, StringComparison.Ordinal) && request.Instruction.Contains(firstSteer, StringComparison.Ordinal))
            {
                followed.TrySetResult();
                body = Reply("Covered.");
            }
            else if (message.Contains(running, StringComparison.Ordinal))
            {
                step1.TrySetResult();
                await releaseStep1.Task.WaitAsync(token);
                body = Reply("Reading.", false);
            }
            else if (message.Contains(other, StringComparison.Ordinal))
            {
                otherIn.TrySetResult();
                await releaseOther.Task.WaitAsync(token);
                body = Reply("Warmed.");
            }
            else body = Reply("Done.");
            return new RawCompletion(null, body.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 4);
        var first = session.SendAsync(new(running, [], AgentAim.Clip(clip1)), ct);
        await step1.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(await session.SteerAsync(new(firstSteer, [], whole), ct));
        var second = session.SendAsync(new(other, [], AgentAim.Clip(clip2)), ct);
        await otherIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        releaseStep1.TrySetResult();
        await Task.Delay(200, ct);
        Assert.Single(connector.Requests, request => CurrentMessage(request.Instruction).Contains(running, StringComparison.Ordinal));
        Assert.Null(await session.SteerAsync(new(secondSteer, [], whole), ct));
        releaseOther.TrySetResult();
        await followed.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await first.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await second.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var requests = connector.Requests;
        var followedIndex = Array.FindIndex(requests.ToArray(), request => CurrentMessage(request.Instruction).Contains(running, StringComparison.Ordinal)
            && request.Instruction.Contains(firstSteer, StringComparison.Ordinal));
        var convertedIndex = Array.FindIndex(requests.ToArray(), request => CurrentMessage(request.Instruction).Contains(secondSteer, StringComparison.Ordinal));
        Assert.True(followedIndex >= 0 && convertedIndex > followedIndex);
    }

    private sealed record MutualWaitRig(AgentChatSession Session, ScriptedConnector Connector, JsonNode Vector, Task Clip1, Task Clip2,
        TaskCompletionSource[] Clip2In, TaskCompletionSource[] Clip2Release);

    /// <summary>Clip 1 waits for the whole project behind Clip 2, whose turn takes three steps. A whole-project steer lands on
    /// Clip 2 during its first step and another during its second; the rig returns with the third step in flight.</summary>
    private static async Task<MutualWaitRig> DeferTwoSteersOnClipTwoAsync(CancellationToken ct)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/steered-turns.json"))!;
        var vector = fixture["mutualWait"]!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1Request = vector["clip1Request"]!.GetValue<string>();
        var clip2Request = vector["clip2Request"]!.GetValue<string>();
        var steers = vector["deferredSteers"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray();
        var whole = System.Text.Json.JsonSerializer.Deserialize<AgentAim>(vector["wholeAim"], System.Text.Json.JsonSerializerOptions.Web)!;
        var clip1In = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource[] Gates() => [.. Enumerable.Range(0, 3).Select(_ => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))];
        var clip2In = Gates();
        var clip2Release = Gates();
        var clip1Calls = 0;
        var clip2Calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentMessage(request.Instruction);
            var body = Reply("Done.");
            if (message.Contains(clip1Request, StringComparison.Ordinal) && Interlocked.Increment(ref clip1Calls) == 1)
            {
                clip1In.TrySetResult();
                await releaseClip1.Task.WaitAsync(token);
                body = Reply("Reading.", false);
            }
            else if (message.Contains(clip2Request, StringComparison.Ordinal))
            {
                var step = Interlocked.Increment(ref clip2Calls) - 1;
                clip2In[step].TrySetResult();
                await clip2Release[step].Task.WaitAsync(token);
                body = Reply("Looking.", step == 2);
            }
            return new RawCompletion(null, body, model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var first = session.SendAsync(new(clip1Request, [], AgentAim.Clip(fixture["clip1"]!.GetValue<string>())), ct);
        await clip1In.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(await session.SteerAsync(new(vector["clip1Steer"]!.GetValue<string>(), [], whole), ct));
        var second = session.SendAsync(new(clip2Request, [], AgentAim.Clip(fixture["clip2"]!.GetValue<string>())), ct);
        await clip2In[0].Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        releaseClip1.TrySetResult();
        await UntilAsync("Clip 1 to wait", () => WaitingMoves(session) == 1);
        for (var step = 0; step < steers.Length; step++)
        {
            Assert.Null(await session.SteerAsync(new(steers[step], [], whole), ct));
            clip2Release[step].TrySetResult();
            await clip2In[step + 1].Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        }
        // Clip 2 went on without them: neither steer is part of any step it sent.
        Assert.DoesNotContain(connector.Requests, request => steers.Any(steer => request.Instruction.Contains(steer, StringComparison.Ordinal)));
        return new(session, connector, vector, first, second, clip2In, clip2Release);
    }

    /// <summary>Two turns that would wait on each other: the later one goes on for several steps without its deferred steers,
    /// and each of them then goes out once as its own request, in the order they were accepted.</summary>
    [Fact]
    public async Task SteersDeferredDuringAMultiStepReplyEachGoOutOnce()
    {
        var ct = Cancellation;
        var rig = await DeferTwoSteersOnClipTwoAsync(ct);
        rig.Clip2Release[2].TrySetResult();
        await rig.Clip1.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await rig.Clip2.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await rig.Session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var texts = rig.Vector["expectedSends"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray();
        Assert.Equal(texts, rig.Connector.Requests.Select(request =>
            texts.Distinct().Single(text => CurrentMessage(request.Instruction).Contains(text, StringComparison.Ordinal))));
        Assert.Empty(rig.Session.TakeRefusedRequests());
        Assert.Empty(rig.Session.QueuedRequests);
    }

    /// <summary>Stop during a later step hands back each deferred steer once, in the order they were accepted.</summary>
    [Fact]
    public async Task StopQuotesEachDeferredSteerOnce()
    {
        var ct = Cancellation;
        var rig = await DeferTwoSteersOnClipTwoAsync(ct);
        var sent = rig.Connector.Requests.Count;
        rig.Session.Stop();
        rig.Clip2Release[2].TrySetResult();
        await rig.Clip1.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await rig.Clip2.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await rig.Session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var unsent = rig.Session.TakeRefusedRequests();
        Assert.Equal(rig.Vector["expectedUnsentAfterStop"]!.AsArray().Select(item => item!.GetValue<string>()), unsent.Select(item => item.Request.Text));
        Assert.All(unsent, item => Assert.Equal(AgentChatSession.StoppedBeforeSentReason, item.Reason));
        Assert.Equal(sent, rig.Connector.Requests.Count);
        Assert.Empty(rig.Session.QueuedRequests);
    }

    /// <summary>A steer that would move the turn never overtakes one the turn already deferred, even once the other turn stopped
    /// waiting: both become requests, in the order they were accepted.</summary>
    [Fact]
    public async Task ALaterMoveNeverOvertakesADeferredSteer()
    {
        var ct = Cancellation;
        var rig = await DeferTwoSteersOnClipTwoAsync(ct);
        const string later = "Finish with the whole project.";
        var clip1Text = rig.Vector["clip1Request"]!.GetValue<string>();
        rig.Session.Stop(rig.Session.RunningTurns.Single(turn => turn.RequestText == clip1Text).Id);
        await rig.Clip1.WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Null(await rig.Session.SteerAsync(new(later, [], AgentAim.Words("tape", ["w1"])), ct));
        rig.Clip2Release[2].TrySetResult();
        await rig.Clip2.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await rig.Session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        string[] steers = [.. rig.Vector["deferredSteers"]!.AsArray().Select(item => item!.GetValue<string>()), later];
        Assert.Equal(steers, rig.Connector.Requests.Skip(4).Select(request =>
            steers.Single(steer => CurrentMessage(request.Instruction).Contains(steer, StringComparison.Ordinal))));
    }

    /// <summary>A turn steered onto Clip 2 still owns the change it made on Clip 1: a decision on that change waits until the turn
    /// ends, while an earlier turn's change on Clip 1 stays editable.</summary>
    [Fact]
    public async Task ASteeredTurnsOwnChangeWaitsWhileOtherChangesOnItsOldClipStayEditable()
    {
        var ct = Cancellation;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/steered-turns.json"))!;
        var vector = fixture["ownChange"]!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = AgentAim.Clip(fixture["clip1"]!.GetValue<string>());
        var earlier = vector["earlierRequest"]!.GetValue<string>();
        var text = vector["request"]!.GetValue<string>();
        var steer = vector["steer"]!.GetValue<string>();
        TaskCompletionSource Gate() => new(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondIn = Gate();
        var releaseSecond = Gate();
        var steeredIn = Gate();
        var releaseSteered = Gate();
        var calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            JsonObject body;
            if (CurrentMessage(request.Instruction).Contains(earlier, StringComparison.Ordinal))
                body = Reply("Cut it.", true, [vector["earlierProposal"]]);
            else if (request.Instruction.Contains(steer, StringComparison.Ordinal))
            {
                steeredIn.TrySetResult();
                await releaseSteered.Task.WaitAsync(token);
                body = Reply("Warmed up Clip 2.", true, [vector["steerProposal"]]);
            }
            else if (Interlocked.Increment(ref calls) == 1) body = Reply("Sped up Clip 1.", false, [vector["proposal"]]);
            else
            {
                secondIn.TrySetResult();
                await releaseSecond.Task.WaitAsync(token);
                body = Reply("Looking again.", false);
            }
            return new RawCompletion(null, body, model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new(earlier, [], clip1), ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var running = session.SendAsync(new(text, [], clip1), ct);
        await secondIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        AgentTurn Row(string request) => session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == request);
        var old = Row(earlier);
        var own = Row(text);
        var ownChange = Assert.Single(own.Changes);
        Assert.True(session.MayPublishOver(own.Id, ownChange.Id));
        Assert.True(session.MayPublishOver(old.Id, old.Changes[0].Id));

        Assert.Null(await session.SteerAsync(new(steer, [], AgentAim.Clip(fixture["clip2"]!.GetValue<string>())), ct));
        releaseSecond.TrySetResult();
        await steeredIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.False(session.MayPublishOver(old.Id, old.Changes[0].Id));
        Assert.True(session.MayPublishOver(own.Id, ownChange.Id));

        releaseSteered.TrySetResult();
        await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var ended = Row(text);
        Assert.Equal(vector["expectedState"]!.GetValue<string>(), ended.State.ToString(), ignoreCase: true);
        Assert.Equal(vector["expectedChanges"]!.GetValue<int>(), ended.Changes.Count);
        Assert.False(session.MayPublishOver(own.Id, ownChange.Id));
    }

    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(60);

    /// <summary>Answers each message from its own list of replies. Every call waits until the test releases it.</summary>
    private sealed class GatedReplies(IReadOnlyDictionary<string, JsonObject[]> replies)
    {
        private readonly System.Collections.Concurrent.ConcurrentDictionary<string, TaskCompletionSource> gates = new(StringComparer.Ordinal);
        private readonly List<string> sent = [];
        internal string[] Sent { get { lock (sent) return [.. sent]; } }
        private TaskCompletionSource Gate(string kind, string text, int call) =>
            gates.GetOrAdd($"{kind} {call} {text}", _ => new(TaskCreationOptions.RunContinuationsAsynchronously));
        internal Task In(string text, int call) => Gate("in", text, call).Task.WaitAsync(Limit, Cancellation);
        internal void Release(string text, params int[] calls) { foreach (var call in calls) Gate("out", text, call).TrySetResult(); }
        internal ScriptedConnector Connector() => new(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentMessage(request.Instruction);
            var text = replies.Keys.Single(key => message.Contains(key, StringComparison.Ordinal));
            int call;
            lock (sent)
            {
                sent.Add(text);
                call = sent.Count(item => item == text);
            }
            Gate("in", text, call).TrySetResult();
            await Gate("out", text, call).Task.WaitAsync(Limit, token);
            return new RawCompletion(null, replies[text][call - 1].DeepClone(), model, new StopKind.Complete(), null, null);
        });
    }

    private static async Task UntilAsync(string what, Func<bool> condition)
    {
        var deadline = DateTimeOffset.UtcNow + Limit;
        while (!condition() && DateTimeOffset.UtcNow < deadline) await Task.Delay(5, Cancellation);
        Assert.True(condition(), $"Timed out waiting for {what}");
    }

    private sealed record SourceTurnRig(AgentChatSession Session, GatedReplies Script, Task Resuming, string SourceId, AgentAim ChangeAim,
        AgentAim Clip1, AgentAim Clip2, JsonNode Own, JsonNode Revise)
    {
        internal string Source => Text(Own, "request");
        internal static string Text(JsonNode node, string key) => node[key]!.GetValue<string>();
        internal AgentTurn Row(string text) => Session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == text);
        internal bool Ended(string text) => Session.Project.AgentThread!.Turns.Any(turn => turn.Request.Text == text
            && turn.State is not (AgentTurnState.Queued or AgentTurnState.Running));
        internal double? Speed => Session.Project.ClipControls.FirstOrDefault(entry => entry.ClipId == Clip1.ClipId)?.Speed;
        internal async Task IdleAsync()
        {
            await Resuming.WaitAsync(Limit, Cancellation);
            await UntilAsync("the chat to go idle", () => !Session.IsBusy);
        }
    }

    /// <summary>The source turn changed Clip 1's speed, ran out of steps and was continued: its first resumed step is in
    /// flight on Clip 1. <paramref name="after"/> are its replies from that step on.</summary>
    private static async Task<SourceTurnRig> ContinuedSourceTurnAsync(int budget, Func<JsonNode, JsonNode, JsonObject[]> after,
        Func<JsonNode, JsonNode, Dictionary<string, JsonObject[]>> others)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/steered-turns.json"))!;
        var own = fixture["ownChange"]!;
        var revise = fixture["queuedRevise"]!;
        var source = SourceTurnRig.Text(own, "request");
        var replies = others(own, revise);
        replies[source] = [Reply("Sped up Clip 1.", false, [own["proposal"]]),
            .. Enumerable.Range(0, budget - 1).Select(_ => Reply("Looking.", false)), .. after(own, revise)];
        var script = new GatedReplies(replies);
        var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>())),
            FixtureLoader.SharedRoot, script.Connector(), "fixture", stepBudget: budget);
        var clip1 = AgentAim.Clip(fixture["clip1"]!.GetValue<string>());
        script.Release(source, [.. Enumerable.Range(1, budget)]);
        await session.SendAsync(new(source, [], clip1), Cancellation).WaitAsync(Limit, Cancellation);
        await UntilAsync("the step limit", () => !session.IsBusy);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        var row = Assert.Single(session.Project.AgentThread!.Turns);
        var resuming = session.ResumeAsync(Cancellation);
        await script.In(source, budget + 1);
        return new(session, script, resuming, row.Id, AgentAim.Change(row.Id, Assert.Single(row.Changes).Id), clip1,
            AgentAim.Clip(fixture["clip2"]!.GetValue<string>()), own, revise);
    }

    /// <summary>A Revise queued behind the turn that made its change stays queued when a steer moves that turn to another clip,
    /// and goes out once the turn ended. Both edits are saved, whichever reply is ready first, and while a request on an
    /// unrelated clip still runs.</summary>
    [Theory, InlineData(true, false), InlineData(false, false), InlineData(false, true)]
    public async Task AQueuedReviseWaitsForTheTurnThatMadeTheChange(bool reviseReplyFirst, bool unrelatedRuns)
    {
        var rig = await ContinuedSourceTurnAsync(2,
            (own, _) => [Reply("Looking.", false), Reply("Warmed up Clip 2.", true, [own["steerProposal"]])],
            (_, revise) => new()
            {
                [SourceTurnRig.Text(revise, "revise")] = [Reply("Slowed it.", true, [revise["reviseProposal"]])],
                [SourceTurnRig.Text(revise, "unrelatedRequest")] = [Reply("Checked.")],
            });
        var text = SourceTurnRig.Text(rig.Revise, "revise");
        var unrelated = SourceTurnRig.Text(rig.Revise, "unrelatedRequest");
        Assert.Null(await rig.Session.SendAsync(new(text, [], rig.ChangeAim), Cancellation));
        Assert.Null(await rig.Session.SteerAsync(new(SourceTurnRig.Text(rig.Own, "steer"), [], rig.Clip2), Cancellation));
        rig.Script.Release(rig.Source, 3);
        await rig.Script.In(rig.Source, 4);
        if (unrelatedRuns)
        {
            Assert.Null(await rig.Session.SendAsync(new(unrelated, [], AgentAim.Clip(SourceTurnRig.Text(rig.Revise, "unrelatedClip"))), Cancellation));
            await rig.Script.In(unrelated, 1);
        }
        if (reviseReplyFirst)
        {
            rig.Script.Release(text, 1);
            // Time for the request to go out and end, if anything let it start now.
            await Task.Delay(300, Cancellation);
        }
        Assert.Equal(AgentTurnState.Running, rig.Row(rig.Source).State);
        rig.Script.Release(rig.Source, 4);
        await UntilAsync("the source turn's end", () => rig.Ended(rig.Source));
        rig.Script.Release(text, 1);
        await UntilAsync("the revision's end", () => rig.Ended(text));
        await UntilAsync("only the unrelated request to keep the chat busy", () => rig.Session.IsBusy == unrelatedRuns);
        rig.Script.Release(unrelated, 1);
        await rig.IdleAsync();
        Assert.Equal([rig.Source, rig.Source, rig.Source, rig.Source, text], rig.Script.Sent.Where(item => item != unrelated));
        Assert.Equal(AgentTurnState.Pending, rig.Row(rig.Source).State);
        Assert.Equal(2, rig.Row(rig.Source).Changes.Count);
        Assert.Contains(rig.Session.Project.ClipControls, entry => entry.ClipId == rig.Clip2.ClipId);
        Assert.Equal(rig.Revise["expectedSpeed"]!.GetValue<double>(), rig.Speed);
        Assert.Equal(AgentTurnState.Kept, rig.Row(text).State);
        Assert.Empty(rig.Session.TakeRefusedRequests());
    }

    /// <summary>A Revise sent while its source turn waits for spending approval goes out only after Allow resumed that turn and
    /// it ended, though a steer moved it to another clip meanwhile.</summary>
    [Fact]
    public async Task AReviseSentDuringApprovalWaitsForTheResumedTurn()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/steered-turns.json"))!;
        var (own, revise) = (fixture["ownChange"]!, fixture["queuedRevise"]!);
        var (source, text) = (SourceTurnRig.Text(own, "request"), SourceTurnRig.Text(revise, "revise"));
        var script = new GatedReplies(new Dictionary<string, JsonObject[]>
        {
            [source] = [Reply("Sped up Clip 1.", false, [own["proposal"]]), Reply("Looking.", false), Reply("Warmed up Clip 2.", true, [own["steerProposal"]])],
            [text] = [Reply("Slowed it.", true, [revise["reviseProposal"]])],
        });
        var connector = script.Connector();
        var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText(SourceTurnRig.Text(fixture, "project"))),
            FixtureLoader.SharedRoot, connector, "fixture");
        AgentTurn Row(string request) => session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == request);
        var sending = session.SendAsync(new(source, [], AgentAim.Clip(SourceTurnRig.Text(fixture, "clip1"))), Cancellation);
        await script.In(source, 1);
        connector.AuthMethod = "api_key";
        script.Release(source, 1);
        await UntilAsync("the approval banner", () => session.ApprovalBanner is not null && !session.IsBusy);
        await sending.WaitAsync(Limit, Cancellation);
        var row = Row(source);
        Assert.Null(await session.SendAsync(new(text, [], AgentAim.Change(row.Id, Assert.Single(row.Changes).Id)), Cancellation));
        var allowing = session.RespondAsync(session.ApprovalBanner!, true, Cancellation);
        await script.In(source, 2);
        Assert.Null(await session.SteerAsync(new(SourceTurnRig.Text(own, "steer"), [], AgentAim.Clip(SourceTurnRig.Text(fixture, "clip2"))), Cancellation));
        script.Release(text, 1);
        script.Release(source, 2);
        await script.In(source, 3);
        // Time for the Revise to go out and end, if anything let it start now.
        await Task.Delay(300, Cancellation);
        script.Release(source, 3);
        Assert.Null(await allowing.WaitAsync(Limit, Cancellation));
        await UntilAsync("both requests", () => !session.IsBusy);
        Assert.Equal([source, source, source, text], script.Sent);
        Assert.Equal((AgentTurnState.Pending, 2), (Row(source).State, Row(source).Changes.Count));
        Assert.Equal(AgentTurnState.Kept, Row(text).State);
        Assert.Equal(revise["expectedSpeed"]!.GetValue<double>(), session.Project.ClipControls.Single(entry => entry.ClipId == SourceTurnRig.Text(fixture, "clip1")).Speed);
        Assert.Empty(session.TakeRefusedRequests());
    }

    /// <summary>A running turn steered onto another running turn's change can't revise it early, and its next step waits for
    /// that turn to end, though it stays on its own clip.</summary>
    [Fact]
    public async Task ASteerAimedAtARunningTurnsChangeWaitsForThatTurn()
    {
        var rig = await ContinuedSourceTurnAsync(2,
            (own, _) => [Reply("Looking.", false), Reply("Warmed up Clip 2.", true, [own["steerProposal"]])],
            (_, revise) => new()
            {
                [SourceTurnRig.Text(revise, "otherRequest")] = [Reply("Slowed it.", false, [revise["reviseProposal"]]), Reply("Slowed it.", true, [revise["reviseProposal"]])],
            });
        var other = SourceTurnRig.Text(rig.Revise, "otherRequest");
        Assert.Null(await rig.Session.SteerAsync(new(SourceTurnRig.Text(rig.Own, "steer"), [], rig.Clip2), Cancellation));
        rig.Script.Release(rig.Source, 3);
        await rig.Script.In(rig.Source, 4);
        Assert.Null(await rig.Session.SendAsync(new(other, [], rig.Clip1), Cancellation));
        await rig.Script.In(other, 1);
        Assert.Null(await rig.Session.SteerAsync(new(SourceTurnRig.Text(rig.Revise, "revise"), [], rig.ChangeAim), Cancellation));
        rig.Script.Release(other, 1);
        await UntilAsync("the first step's result", () => rig.Row(other).Steps.Count == 1);
        Assert.Contains(SourceTurnRig.Text(rig.Revise, "expectedRefusal"), rig.Row(other).Steps[0].Digest, StringComparison.Ordinal);
        await Task.Delay(300, Cancellation);
        Assert.Equal(1, rig.Script.Sent.Count(text => text == other));
        Assert.Equal(AgentTurnState.Running, rig.Row(rig.Source).State);
        rig.Script.Release(rig.Source, 4);
        await rig.Script.In(other, 2);
        Assert.Equal((AgentTurnState.Pending, 2), (rig.Row(rig.Source).State, rig.Row(rig.Source).Changes.Count));
        rig.Script.Release(other, 2);
        await rig.IdleAsync();
        Assert.Equal(rig.Revise["expectedSpeed"]!.GetValue<double>(), rig.Speed);
        Assert.Equal((AgentTurnState.Pending, 2), (rig.Row(rig.Source).State, rig.Row(rig.Source).Changes.Count));
        Assert.Empty(rig.Session.TakeRefusedRequests());
    }

    /// <summary>The source turn waits for the whole project behind another turn, which is steered onto the source turn's change:
    /// neither waits on the other. The later steer becomes its own request and goes out after both ended.</summary>
    [Fact]
    public async Task ASteerOntoTheChangeOfATurnWaitingBackIsDeferred()
    {
        var rig = await ContinuedSourceTurnAsync(3,
            (_, _) => [Reply("Looking.", false), Reply("Looking.", false), Reply("Checked.")],
            (_, revise) => new()
            {
                [SourceTurnRig.Text(revise, "otherRequest")] = [Reply("Tidying.", false), Reply("Tidied.")],
                [SourceTurnRig.Text(revise, "revise")] = [Reply("Slowed it.", true, [revise["reviseProposal"]])],
            });
        var other = SourceTurnRig.Text(rig.Revise, "otherRequest");
        var text = SourceTurnRig.Text(rig.Revise, "revise");
        Assert.Null(await rig.Session.SteerAsync(new(SourceTurnRig.Text(rig.Own, "steer"), [], rig.Clip2), Cancellation));
        rig.Script.Release(rig.Source, 4);
        await rig.Script.In(rig.Source, 5);
        Assert.Null(await rig.Session.SteerAsync(new(SourceTurnRig.Text(rig.Revise, "wholeSteer"), [], AgentAim.Words("tape", ["w1"])), Cancellation));
        Assert.Null(await rig.Session.SendAsync(new(other, [], rig.Clip1), Cancellation));
        await rig.Script.In(other, 1);
        rig.Script.Release(rig.Source, 5);
        await UntilAsync("the source turn to wait", () => WaitingMoves(rig.Session) == 1);
        Assert.Null(await rig.Session.SteerAsync(new(text, [], rig.ChangeAim), Cancellation));
        rig.Script.Release(other, 1, 2);
        rig.Script.Release(rig.Source, 6);
        rig.Script.Release(text, 1);
        await rig.IdleAsync();
        Assert.Equal([other, other, rig.Source, text], rig.Script.Sent.Skip(5));
        Assert.Equal(rig.Revise["expectedSpeed"]!.GetValue<double>(), rig.Speed);
        Assert.Equal((AgentTurnState.Pending, 1), (rig.Row(rig.Source).State, rig.Row(rig.Source).Changes.Count));
        Assert.Empty(rig.Session.TakeRefusedRequests());
    }

    /// <summary>How many running turns wait to move to another scope.</summary>
    private static int WaitingMoves(AgentChatSession session) => ((System.Collections.ICollection)typeof(AgentChatSession)
        .GetField("scopeWaiters", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!.GetValue(session)!).Count;

    [Fact]
    public async Task StoppingASteerThatIsWaitingQuotesIt()
    {
        var ct = Cancellation;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        const string running = "Speed up Clip 1.";
        const string owner = "Warm up Clip 2.";
        const string steer = "Follow onto clip two.";
        var step1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var ownerIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseStep1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseOwner = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentMessage(request.Instruction);
            JsonNode body;
            if (message.Contains(running, StringComparison.Ordinal))
            {
                step1.TrySetResult();
                await releaseStep1.Task.WaitAsync(token);
                body = Reply("Reading.", false);
            }
            else if (message.Contains(owner, StringComparison.Ordinal))
            {
                ownerIn.TrySetResult();
                await releaseOwner.Task.WaitAsync(token);
                body = Reply("Warmed.");
            }
            else body = Reply("Done.");
            return new RawCompletion(null, body.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 4);
        var first = session.SendAsync(new(running, [], AgentAim.Clip(clip1)), ct);
        await step1.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        var turnId = Assert.Single(session.RunningTurns, turn => turn.RequestText == running).Id;
        Assert.Null(await session.SteerAsync(new(steer, [], AgentAim.Clip(clip2)), ct));
        var second = session.SendAsync(new(owner, [], AgentAim.Clip(clip2)), ct);
        await ownerIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        releaseStep1.TrySetResult();
        await Task.Delay(200, ct);
        session.Stop(turnId);
        await first.WaitAsync(TimeSpan.FromSeconds(10), ct);
        releaseOwner.TrySetResult();
        await second.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Contains(session.TakeRefusedRequests(), item => item.Request.Text == steer && item.Reason == AgentChatSession.StoppedBeforeSentReason);
        Assert.Single(connector.Requests, request => CurrentMessage(request.Instruction).Contains(running, StringComparison.Ordinal));
    }
}
