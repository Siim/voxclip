#pragma warning disable CS1591
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>Replays the shared thread-approval vector (#112): queueing and parallel work run only on a thread that needs no
/// approval, queued requests stay ordinary saved rows, and Allow resumes a turn its check stopped before the queue runs. The
/// Mac replays the same cases.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatThreadApprovalTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;
    private static readonly TimeSpan Bound = TimeSpan.FromSeconds(10);

    /// <summary>The request without its thread history, which repeats earlier turns' messages.</summary>
    private static string WithoutHistory(string instruction)
    {
        const string header = "THREAD HISTORY (data)\n";
        var start = instruction.IndexOf(header, StringComparison.Ordinal);
        if (start < 0) return instruction;
        var line = instruction.IndexOf('\n', start + header.Length);
        return instruction[..start] + (line < 0 ? "" : instruction[line..]);
    }

    [Fact]
    public async Task EverySharedApprovalCaseReplays()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/thread-approval.json"))!;
        var clips = JsonNode.Parse(FixtureLoader.ReadText(vector["fixture"]!.GetValue<string>()))!;
        var cases = vector["cases"]!.AsArray();
        Assert.True(cases.Count >= 10);
        foreach (var testCase in cases) await ReplayAsync(testCase!, vector["replies"]!.AsArray(), clips);
    }

    private static async Task ReplayAsync(JsonNode testCase, JsonArray rules, JsonNode clips)
    {
        var used = new Dictionary<string, int>(StringComparer.Ordinal);
        // Each call's rule, in the order the connector got them.
        var calledRules = new List<string>();
        ScriptedConnector? connector = null;
        connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, ct) =>
        {
            var sent = WithoutHistory(request.Instruction);
            JsonObject reply;
            string? billing = null;
            if (rules.FirstOrDefault(rule => sent.Contains(rule!["when"]!.GetValue<string>(), StringComparison.Ordinal)) is { } rule)
            {
                var when = rule["when"]!.GetValue<string>();
                int index;
                lock (used)
                {
                    index = used.GetValueOrDefault(when);
                    used[when] = index + 1;
                    calledRules.Add(when);
                }
                var steps = rule["steps"]!.AsArray();
                var step = steps[Math.Min(index, steps.Count - 1)]!;
                reply = new JsonObject { ["say"] = step["say"]!.GetValue<string>(), ["calls"] = new JsonArray(), ["done"] = step["done"]!.GetValue<bool>() };
                if (step["question"] is { } question) reply["question"] = question.DeepClone();
                billing = step["billingAfter"]?.GetValue<string>();
            }
            else reply = new JsonObject { ["say"] = "Unscripted.", ["calls"] = new JsonArray(), ["done"] = true };
            if (billing is not null) connector!.AuthMethod = billing == "key" ? "api_key" : "plan";
            return Task.FromResult(new RawCompletion(null, reply, model, new StopKind.Complete(), null, null));
        });
        var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>())),
            FixtureLoader.SharedRoot, connector, "fixture");
        var label = testCase["name"]!.GetValue<string>();
        var ops = testCase["ops"]!.AsArray();
        for (var index = 0; index < ops.Count; index++)
        {
            var op = ops[index]!;
            var name = op["op"]!.GetValue<string>();
            var at = $"{label}, op {index} {name}";
            switch (name)
            {
                case "billing":
                    connector.AuthMethod = op["value"]!.GetValue<string>() == "key" ? "api_key" : "plan";
                    break;
                case "available":
                    connector.Status = op["value"]!.GetValue<bool>() ? new ConnectorStatus.Ready() : new ConnectorStatus.Unavailable("The connector is offline.");
                    break;
                case "send":
                    var clip = clips[op["clip"]!.GetValue<string>()]!.GetValue<string>();
                    await Bounded(at, session.SendAsync(new(op["text"]!.GetValue<string>(), [], AgentAim.Clip(clip)), Cancellation));
                    break;
                case "allow":
                    var needed = session.NeededApproval ?? throw new Xunit.Sdk.XunitException($"{at}: nothing needs approval");
                    await Bounded(at, session.RespondAsync(needed, true, Cancellation));
                    await Bounded(at, session.WaitUntilIdleAsync(Cancellation));
                    break;
                case "stop":
                    var stopText = op["text"]!.GetValue<string>();
                    var stopped = session.Project.AgentThread?.Turns.FirstOrDefault(turn => turn.Request.Text == stopText)
                        ?? throw new Xunit.Sdk.XunitException($"{at}: no {stopText}");
                    session.Stop(stopped.Id);
                    break;
                case "notNow":
                    var banner = session.ApprovalBanner ?? throw new Xunit.Sdk.XunitException($"{at}: no banner");
                    await Bounded(at, session.RespondAsync(banner, false, Cancellation));
                    break;
                case "remove":
                    var text = op["text"]!.GetValue<string>();
                    var item = session.QueuedRequests.FirstOrDefault(queued => queued.Request.Text == text)
                        ?? throw new Xunit.Sdk.XunitException($"{at}: {text} is not waiting");
                    Assert.True(session.RemoveQueued(item.Id), at);
                    break;
                case "resume":
                    session.ResumeQueued();
                    await Bounded(at, session.WaitUntilIdleAsync(Cancellation));
                    break;
                case "resumeTurn":
                    await Bounded(at, session.ResumeAsync(ct: Cancellation));
                    await Bounded(at, session.WaitUntilIdleAsync(Cancellation));
                    break;
                case "reopen":
                    session.Close();
                    var saved = AgentTurns.RecoveringAfterRelaunch(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project)));
                    session = new AgentChatSession(saved, FixtureLoader.SharedRoot, connector, "fixture");
                    break;
                case "expect":
                    string[] calledSoFar;
                    lock (used) calledSoFar = [.. calledRules];
                    Expect(op, session, connector, calledSoFar, at);
                    break;
                default:
                    throw new Xunit.Sdk.XunitException($"{at}: unknown op");
            }
        }
        session.Close();
    }

    private static void Expect(JsonNode op, AgentChatSession session, ScriptedConnector connector, string[] called, string at)
    {
        if (op["banner"] is { } banner)
        {
            Assert.True((session.ApprovalBanner is not null) == banner.GetValue<bool>(), $"{at}: banner");
            Assert.True((session.Activity.ApprovalBanner is not null) == banner.GetValue<bool>(), $"{at}: activity banner");
        }
        if (op["waiting"] is { } waiting)
        {
            Assert.True((session.NeededApproval is not null) == waiting.GetValue<bool>(), $"{at}: waiting for approval");
            Assert.True((session.Activity.NeededApproval is not null) == waiting.GetValue<bool>(), $"{at}: activity waiting for approval");
        }
        if (op["queue"] is JsonArray queue)
        {
            var actual = session.QueuedRequests.Select(item => item.Request.Text).ToArray();
            Assert.True(queue.Select(row => row!.GetValue<string>()).SequenceEqual(actual), $"{at}: queue [{string.Join(", ", actual)}]");
        }
        if (op["questions"] is JsonArray questions)
            Assert.True(questions.Select(item => item!.GetValue<string>()).SequenceEqual(session.OpenQuestions.Select(item => item.Question.Text)), $"{at}: questions");
        if (op["handedBack"] is JsonObject back)
        {
            // A request that isn't sent comes back in the quote with its reason (#112); an answer is an ordinary request.
            var reason = back["reason"]!.GetValue<string>() switch
            {
                "checkFailed" => AgentChatSession.CheckFailedReason,
                var other => other,
            };
            var taken = session.TakeRefusedRequests();
            Assert.True(taken.Select(item => item.Request.Text).SequenceEqual([back["text"]!.GetValue<string>()]), $"{at}: handed back");
            Assert.True(taken.Select(item => item.Reason).SequenceEqual([reason]), $"{at}: its reason");
            Assert.True(!session.IsRunning && session.RunningTurns.Count == 0, $"{at}: nothing is left running");
        }
        if (op["calls"] is { } calls) Assert.True(connector.Requests.Count == calls.GetValue<int>(), $"{at}: connector calls {connector.Requests.Count}");
        if (op["sent"] is JsonArray sent)
            Assert.True(sent.Select(item => item!.GetValue<string>()).SequenceEqual(called), $"{at}: calls in order [{string.Join(", ", called)}]");
        if (op["rows"] is JsonObject rows)
        {
            var turns = session.Project.AgentThread?.Turns ?? [];
            foreach (var (text, expected) in rows.OrderBy(pair => pair.Key, StringComparer.Ordinal))
            {
                var turn = turns.FirstOrDefault(item => item.Request.Text == text);
                if (expected is null)
                {
                    Assert.True(turn is null, $"{at}: {text} should be gone");
                    continue;
                }
                var state = expected.GetValue<string>();
                Assert.True(string.Equals(turn?.State.ToString(), state, StringComparison.OrdinalIgnoreCase), $"{at}: {text} state {turn?.State}");
            }
        }
    }

    /// <summary>WRITABILITY3: Allow while the project can't be written holds both approval-stopped resumes, and Continue runs both.</summary>
    [Fact]
    public async Task TwoHeldApprovalResumesBothContinue()
    {
        var hold = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sent = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, ct) =>
        {
            var n = Interlocked.Increment(ref sent);
            if (n <= 2) await hold.Task.WaitAsync(ct);
            var body = new JsonObject { ["say"] = n <= 2 ? "Reading." : "Done.", ["calls"] = new JsonArray(), ["done"] = n > 2 };
            return new RawCompletion(null, body, model, new StopKind.Complete(), null, null);
        });
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>())),
            FixtureLoader.SharedRoot, connector, "fixture");
        var clip1 = clips["clip1"]!.GetValue<string>();
        var clip2 = clips["clip2"]!.GetValue<string>();
        var first = session.SendAsync(new AgentRequest("Tighten one", [], AgentAim.Clip(clip1)), Cancellation);
        var second = session.SendAsync(new AgentRequest("Tighten two", [], AgentAim.Clip(clip2)), Cancellation);
        await UntilAsync("both sent", () => connector.Requests.Count == 2);
        connector.AuthMethod = "api_key";
        hold.TrySetResult();
        await first.WaitAsync(Bound, Cancellation);
        await second.WaitAsync(Bound, Cancellation);
        await UntilAsync("approval", () => session.NeededApproval is not null && !session.IsRunning);
        session.WriteReason = () => "Missing";
        Assert.Null(await session.RespondAsync(session.NeededApproval!, true, Cancellation).WaitAsync(Bound, Cancellation));
        session.WriteReason = null;
        await session.ResumeAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(4, connector.Requests.Count);
        Assert.False(session.ResumeHeldForWrite);
    }

    /// <summary>WRITABILITY3: pausing two resumes in their checks keeps both, and Continue runs both.</summary>
    [Fact]
    public async Task PauseKeepsEveryResumeInPreflight()
    {
        var hold = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var preflight = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var holdChecks = false;
        var sent = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, ct) =>
        {
            var n = Interlocked.Increment(ref sent);
            if (n <= 2) await hold.Task.WaitAsync(ct);
            var body = new JsonObject { ["say"] = n <= 2 ? "Reading." : "Done.", ["calls"] = new JsonArray(), ["done"] = n > 2 };
            return new RawCompletion(null, body, model, new StopKind.Complete(), null, null);
        })
        {
            StatusProbe = async (_, ct) =>
            {
                if (holdChecks) await preflight.Task.WaitAsync(ct);
                return new ConnectorStatus.Ready();
            },
        };
        var clips = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText(clips["project"]!.GetValue<string>())),
            FixtureLoader.SharedRoot, connector, "fixture");
        var first = session.SendAsync(new AgentRequest("Tighten one", [], AgentAim.Clip(clips["clip1"]!.GetValue<string>())), Cancellation);
        var second = session.SendAsync(new AgentRequest("Tighten two", [], AgentAim.Clip(clips["clip2"]!.GetValue<string>())), Cancellation);
        await UntilAsync("both sent", () => connector.Requests.Count == 2);
        connector.AuthMethod = "api_key";
        hold.TrySetResult();
        await first.WaitAsync(Bound, Cancellation);
        await second.WaitAsync(Bound, Cancellation);
        await UntilAsync("approval", () => session.NeededApproval is not null && !session.IsRunning);
        holdChecks = true;
        var allowing = session.RespondAsync(session.NeededApproval!, true, Cancellation);
        await UntilAsync("both checking", () => session.Activity.StoppableRequestCount >= 2);
        Assert.True(session.PauseForUnwritable());
        preflight.TrySetResult();
        await allowing.WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.ResumeAsync(Cancellation).WaitAsync(Bound, Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(Bound, Cancellation);
        Assert.Equal(4, connector.Requests.Count);
    }

    private static async Task UntilAsync(string what, Func<bool> condition)
    {
        var deadline = DateTime.UtcNow + Bound;
        while (!condition() && DateTime.UtcNow < deadline) await Task.Delay(2, Cancellation);
        Assert.True(condition(), $"Timed out waiting for {what}");
    }

    /// <summary>Runs one op and fails, rather than hangs, when it doesn't finish within the bound.</summary>
    private static async Task Bounded(string at, Task work)
    {
        try { await work.WaitAsync(Bound, Cancellation); }
        catch (TimeoutException) { throw new Xunit.Sdk.XunitException($"{at} did not finish within {Bound.TotalSeconds} seconds"); }
    }
}
