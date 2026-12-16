using System.Text.Json;
using System.Text.Json.Nodes;
using System.Diagnostics;
using System.Net.Sockets;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Process;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;
using static VoxClip.Core.Tests.Tracks.WinAi.AiTestSupport;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class ProcessAndCliTests
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task LeaveDuringLaunch(bool started)
    {
        var sends = 0;
        var dispatch = new AgentSkillDraft.Dispatch(() => sends++);
        Assert.True(dispatch.BeginSend());
        Assert.False(dispatch.WasSent);
        var settlement = dispatch.SettleForLeaveAsync();
        Assert.False(settlement.IsCompleted);
        Assert.True(dispatch.IsWithdrawRequested);
        if (started) { dispatch.MarkSent(); dispatch.MarkSent(); } else dispatch.FailedToStart();
        Assert.Equal(!started, await settlement.WaitAsync(TestContext.Current.CancellationToken));
        Assert.Equal(started, dispatch.WasSent);
        Assert.Equal(!started, dispatch.WasWithdrawn);
        Assert.Equal(started ? 1 : 0, sends);
        if (!started) Assert.False(dispatch.BeginSend());
    }

    /// <summary>r25 E3 (CHARGES2, JJ5): a process that never starts sent nothing. A priced request's claim is given back: it
    /// isn't sent, so nothing is charged, and its owner can still withdraw it.</summary>
    [Fact]
    public async Task AProcessThatNeverStartsLeavesItsRequestNotSent()
    {
        var directory = Path.GetTempPath();
        var dispatch = new VoxClip.Core.Services.LLM.AgentSkillDraft.Dispatch();
        var request = new ProcessRequest(Path.Combine(directory, "missing-cli-" + Guid.NewGuid().ToString("N")), [], directory, null,
            TimeSpan.FromSeconds(5)) { SkillDraftDispatch = dispatch };
        await Assert.ThrowsAnyAsync<Exception>(() => new ProcessRunner().RunAsync(request, null, TestContext.Current.CancellationToken));
        Assert.False(dispatch.WasSent);
        Assert.True(dispatch.Withdraw());
    }

    [Fact]
    public async Task PaidWindowsProcessChargesOnlyAfterLaunch()
    {
        if (!OperatingSystem.IsWindows()) return;
        var root = Directory.CreateTempSubdirectory();
        try
        {
            // where.exe parses its quoted arguments normally; cmd.exe would not treat a quoted "/c" as a switch.
            var refused = new AgentSkillDraft.Dispatch();
            var request = new ProcessRequest(Path.Combine(Environment.SystemDirectory, "where.exe"),
                ["cmd"], root.FullName, null, TimeSpan.FromSeconds(10)) { SkillDraftDispatch = refused };
            var runner = new ProcessRunner();
            var missing = request with { Executable = Path.Combine(root.FullName, "missing.exe") };
            await Assert.ThrowsAsync<IOException>(() => runner.RunAsync(missing, null, CancellationToken.None));
            Assert.False(refused.WasSent);

            var started = new AgentSkillDraft.Dispatch();
            var result = await runner.RunAsync(request with { SkillDraftDispatch = started }, null, CancellationToken.None);
            Assert.Equal(0, result.ExitCode);
            Assert.True(started.WasSent);
            Assert.Contains("cmd.exe", result.StandardOutput, StringComparison.OrdinalIgnoreCase);
        }
        finally { root.Delete(recursive: true); }
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode, "")]
    [InlineData(ConnectorId.ClaudeCode, "staleRead")]
    [InlineData(ConnectorId.ClaudeCode, "noConnection")]
    [InlineData(ConnectorId.ClaudeCode, "partial")]
    [InlineData(ConnectorId.ClaudeCode, "rangeAim")]
    [InlineData(ConnectorId.ClaudeCode, "review")]
    [InlineData(ConnectorId.ClaudeCode, "aimReview")]
    [InlineData(ConnectorId.ClaudeCode, "markSteer")]
    [InlineData(ConnectorId.ClaudeCode, "stop")]
    [InlineData(ConnectorId.Codex, "")]
    [InlineData(ConnectorId.Codex, "staleRead")]
    [InlineData(ConnectorId.Codex, "noConnection")]
    [InlineData(ConnectorId.Codex, "partial")]
    [InlineData(ConnectorId.Codex, "stop")]
    [InlineData(ConnectorId.Codex, "error")]
    [InlineData(ConnectorId.Codex, "network")]
    [InlineData(ConnectorId.Codex, "timeout")]
    [InlineData(ConnectorId.Codex, "modelUnavailable")]
    [InlineData(ConnectorId.Codex, "revision")]
    public async Task ChatReplaysLiveToolsInOneTurn(ConnectorId id, string name)
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-session.json"))!;
        var codex = fixture["codex"]!;
        var expectsFailure = name is "noConnection" or "error" or "network" or "timeout" or "modelUnavailable";
        var scenario = name switch
        {
            "rangeAim" => JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-range-aim.json"))!,
            "review" => JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-review.json"))!,
            "aimReview" => JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-aim-review.json"))!,
            "markSteer" => JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-mark-steer.json"))!,
            "" or "stop" or "revision" => fixture,
            "error" or "network" or "timeout" or "modelUnavailable" => codex[name]!,
            _ => fixture[name]!
        };
        var calls = (scenario["calls"] ?? fixture["calls"])!.AsArray();
        var aim = scenario["aim"]?.Deserialize<AgentAim>(JsonSerializerOptions.Web);
        var initialAim = scenario["initialAim"]?.Deserialize<AgentAim>(JsonSerializerOptions.Web);
        Func<Task>? steerOnce = null;
        string? replayError = null;
        var generationCount = 0;
        // For markSteer this Claude Code lists no image input, so the live session can only take a mark as text.
        var help = Catalog().Provider(id)["cli"]!["detect"]!["help"]!;
        var options = name != "markSteer" ? new JsonObject() : new JsonObject { ["supportedFlags"] = new JsonArray(help["requiredFlags"]!.AsArray()
            .Concat(help["optionalFlags"]!.AsArray()).Select(flag => flag!.GetValue<string>()).Where(flag => flag != "--input-format")
            .Select(flag => (JsonNode)JsonValue.Create(flag)).ToArray()) };
        using var runner = new FixtureProcessRunner(id, Catalog(), options);
        var childPath = Path.Combine(Path.GetDirectoryName(runner.BinaryPath)!, "fixture-child.pid");
        var python = PythonPath();
        var script = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "replays", id == ConnectorId.Codex ? "fake-codex.py" : "fake-claude.py");
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        runner.Generate = async (command, cancellation) =>
        {
            generationCount++;
            if (generationCount == 1 && steerOnce is not null) await steerOnce();
            var environment = new Dictionary<string, string?>(command.Environment!) { ["VOXCLIP_FAKE_CHILD_PID_FILE"] = childPath };
            var result = await new ProcessRunner().RunAsync(command with
                { Executable = python, Arguments = [script, .. command.Arguments], Environment = environment }, null, cancellation);
            if (result.ExitCode == scenario["exitCode"]?.GetValue<int>())
                throw new CliProcessTimeoutException(result.StandardOutput, result.StandardError);
            if (result.ExitCode != 0 && !expectsFailure) replayError = result.StandardError;
            else if (result.ExitCode != 0 && result.StandardError.Length > 0) TestContext.Current.TestOutputHelper!.WriteLine(result.StandardError);
            return result;
        };
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        if (initialAim?.RecordingKey is { } key && scenario["notes"] is JsonArray notes)
            project = project with { Notes = notes.Select(note => new RecordingNote(note!["id"]!.GetValue<string>(), key,
                note["seconds"]!.GetValue<double>(), note["text"]!.GetValue<string>(), false, DateTimeOffset.UnixEpoch)).ToArray() };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "default");
        if (aim is not null) steerOnce = () => session.SteerAsync(new(scenario["message"]!.GetValue<string>(), [], aim), ct);
        if (name == "markSteer") session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(new("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180));
        if (scenario["check"] is not null) session.ReviewLevel = AgentReviewLevel.More;
        var thoughts = new HashSet<string>();
        if (name == "partial") session.OnChange = () => thoughts.Add(session.Activity.ThoughtSummary);
        if (name == "staleRead")
        {
            var word = project.Transcript!.Words[scenario["cutWordIndex"]!.GetValue<int>()];
            session.OnChange = () =>
            {
                var edits = session.Project.Edits;
                if (session.Activity.FinishedSteps.Count == scenario["afterStep"]!.GetValue<int>() && !edits.CutWordIds.Contains(word.Id))
                    session.UpdateProject(session.Project with { Edits = edits with { CutWordIds = [.. edits.CutWordIds, word.Id] } });
            };
        }
        async Task Send(string text)
        {
            await session.SendAsync(new(text, [], initialAim), ct);
            if (session.Status is AgentChatSession.SessionStatus.ApprovalRequired approval) await session.RespondAsync(approval.Approval, true, ct);
        }
        if (name == "stop")
        {
            var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            session.OnChange = () => { if (session.Activity.ThoughtSummary.Length > 0) ready.TrySetResult(); };
            var sending = Send("Stop the fixture.");
            try
            {
                await Task.WhenAny(ready.Task, sending).WaitAsync(TimeSpan.FromSeconds(10), ct);
                Assert.True(File.Exists(childPath), "The fake connector never launched the fixture child.");
                using var child = Process.GetProcessById(int.Parse(await File.ReadAllTextAsync(childPath, ct), System.Globalization.CultureInfo.InvariantCulture));
                var elapsed = Stopwatch.StartNew();
                session.Stop();
                await sending;
                await child.WaitForExitAsync(ct).WaitAsync(TimeSpan.FromSeconds(1), ct);
                if (OperatingSystem.IsWindows()) Assert.True(elapsed.Elapsed < TimeSpan.FromMilliseconds(1500));
                Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
                Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Last().State);
            }
            finally
            {
                session.Stop();
                await sending;
            }
            return;
        }
        await Send(scenario["message"]!.GetValue<string>());
        Assert.True(replayError is null, replayError);
        if (name == "noConnection")
        {
            Assert.Equal(new AgentChatSession.SessionStatus.Failed((id == ConnectorId.Codex ? codex[name]! : scenario)["error"]!.GetValue<string>()), session.Status);
            // The row reserved when the request was admitted (#112) goes again: it never ran, so no turn is left behind and
            // the edit is untouched.
            Assert.Empty(session.Project.AgentThread?.Turns ?? []);
            Assert.Equal(JsonSerializer.Serialize(project.Edits, JsonSerializerOptions.Web),
                JsonSerializer.Serialize(session.Project.Edits, JsonSerializerOptions.Web));
            return;
        }
        Assert.True(session.Project.AgentThread is not null, $"Status {session.Status}, generations {generationCount}");
        if (name == "markSteer")
        {
            // The steer reaches the live session with its next request; without image input it carries the mark as text.
            Assert.Equal(2, session.Project.AgentThread.Turns.Count);
            Assert.True(session.Project.AgentThread.Turns[^1].Request.Aim!.IsSameMark(aim));
            var stdin = runner.Generations[^1].StandardInput ?? "";
            Assert.Contains("Point at what I marked.", stdin);
            Assert.Contains("\"kind\":\"mark\"", stdin);
            Assert.Contains("\"region\":", stdin);
            Assert.DoesNotContain("image/jpeg", stdin);
            return;
        }
        var turn = aim is null ? session.Project.AgentThread.Turns.Last() : session.Project.AgentThread.Turns.First();
        if (name is "error" or "network" or "timeout" or "modelUnavailable")
        {
            AgentChatSession.SessionStatus expected = name switch
            {
                "modelUnavailable" => new AgentChatSession.SessionStatus.ModelUnavailable("default"),
                "network" or "timeout" => new AgentChatSession.SessionStatus.Failed(codex["interruptedProposalStatus"]!.GetValue<string>()),
                _ => new AgentChatSession.SessionStatus.Failed("The chat step failed. The project and paid output are intact.")
            };
            Assert.Equal(expected, session.Status);
            Assert.True(turn.IsPending);
            Assert.Single(session.Project.Edits.Clips, clip => clip.Title == "Opening cut");
            Assert.Equal(scenario["afterCalls"]!.GetValue<int>(), turn.Steps.Count);
            Assert.Equal(1, generationCount);
            return;
        }
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Equal(calls.Select(call => call!["tool"]!.GetValue<string>()), turn.Steps.Select(step => step.Tool));
        Assert.Equal(calls.Select(call => call!["ok"]!.GetValue<bool>()), turn.Steps.Select(step => step.Ok));
        if (aim is not null)
        {
            // r19 W1: a session gets its steers only at its start, so the steer accepted mid-session never moves it. Its tools
            // are checked against the range it went out with, and the steer runs after it as its own request, which the steer's
            // range bounds.
            static string? RefusalOf(AgentTurn row) => JsonNode.Parse(row.Steps.Last().Digest)!["refusal"]?.GetValue<string>();
            var refusal = scenario["refusal"]!.GetValue<string>();
            var turns = session.Project.AgentThread!.Turns;
            Assert.Equal(2, turns.Count);
            var followUp = turns[^1];
            Assert.Equal(initialAim, turn.Request.Aim);
            Assert.StartsWith("Outside what the creator pointed at", RefusalOf(turn));
            Assert.NotEqual(refusal, RefusalOf(turn));
            Assert.Equal(aim, followUp.Request.Aim);
            Assert.Equal(calls.Select(call => call!["ok"]!.GetValue<bool>()), followUp.Steps.Select(step => step.Ok));
            Assert.Equal(refusal, RefusalOf(followUp));
            Assert.Empty(turn.Changes);
            Assert.Empty(followUp.Changes);
            Assert.Equal(project.Edits.Clips.Count, session.Project.Edits.Clips.Count);
            return;
        }
        if (name == "aimReview")
        {
            Assert.Equal(initialAim, turn.Request.Aim);
            Assert.Contains(scenario["refusal"]!.GetValue<string>(), turn.Steps[0].Digest);
            Assert.DoesNotContain("w17", session.Project.Edits.CutWordIds);
            Assert.Contains("w11", session.Project.Edits.CutWordIds);
        }
        if (scenario["check"] is { } check)
        {
            var change = Assert.Single(turn.Changes);
            Assert.Equal((AgentReviewState.NeedsYou, check.GetValue<string>(), scenario["version"]!.GetValue<int>()),
                (turn.ReviewState(change), change.Check, change.ReviewVersion));
            return;
        }
        if (name == "partial")
        {
            Assert.All((id == ConnectorId.Codex ? codex : scenario)["visible"]!.AsArray(), line => Assert.Contains(line!.GetValue<string>(), thoughts));
            Assert.Equal(calls.Select(call => call!["tool"]!.GetValue<string>()), session.Activity.FinishedSteps.Select(step => step.Step.LabelKey));
            return;
        }
        if (name == "staleRead")
        {
            Assert.Contains("the words changed", turn.Steps[1].Digest);
            Assert.True(turn.IsPending);
            return;
        }
        Assert.Equal("captions", Assert.Single(turn.Links!).Panel);
        Assert.Equal(fixture["result"]!["say"]!.GetValue<string>(), turn.Summary);
        Assert.Equal(1, generationCount);
        Assert.True(turn.IsPending);
        if (name == "revision")
        {
            var revision = codex[name]!;
            var clip = Assert.Single(session.Project.Edits.Clips, clip => clip.Title == "Opening cut");
            var workers = new List<AgentChatActivity.Worker>();
            session.OnChange = () => workers.AddRange(session.Activity.Workers);
            await Send(revision["message"]!.GetValue<string>());
            Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
            var thread = session.Project.AgentThread!;
            Assert.Equal(revision["say"]!.GetValue<string>(), thread.Turns.Last().Summary);
            Assert.Equal(turn.Id, Assert.Single(thread.Turns, item => item.IsPending).Id);
            var revised = Assert.Single(session.Project.Edits.Clips, item => item.Id == clip.Id);
            Assert.Equal(project.Transcript!.Words[revision["startWord"]!.GetValue<int>()].Id, revised.StartWordId);
            Assert.Contains(workers, worker => worker.State == AgentChatActivity.WorkerState.Applying);
            Assert.Equal(2, generationCount);
            return;
        }

        var replies = calls.Select(call => new JsonObject { ["say"] = "Working on the opening.", ["done"] = false,
            ["calls"] = new JsonArray(new JsonObject { ["tool"] = call!["tool"]!.DeepClone(), ["args"] = call["args"]!.DeepClone() }) }).ToList();
        var final = fixture["result"]!.DeepClone().AsObject();
        final["calls"] = new JsonArray();
        replies.Add(final);
        var usage = fixture["stepUsage"]!;
        var standIn = new LlmUsage(usage["input_tokens"]!.GetValue<long>(), usage["output_tokens"]!.GetValue<long>(),
            usage["cache_read_input_tokens"]!.GetValue<long>(), usage["cache_creation_input_tokens"]!.GetValue<long>());
        var step = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replies.Select<JsonObject, ScriptedConnector.Reply>(reply => (_, model, _) =>
                Task.FromResult(new RawCompletion(null, reply, model, new StopKind.Complete(), standIn, null))).ToArray()), "default");
        await step.SendAsync(new(fixture["message"]!.GetValue<string>(), []), ct);
        var stepped = step.Project.AgentThread!.Turns.Last();
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(step.Status);
        Assert.Equal(turn.Steps.Select(item => (item.Tool, item.Ok)), stepped.Steps.Select(item => (item.Tool, item.Ok)));
        Assert.Equal(turn.Summary, stepped.Summary);
        Assert.Equal(turn.Changes.Select(change => change.Label), stepped.Changes.Select(change => change.Label));
        Assert.Equal(session.Next, step.Next);
        foreach (var (chat, replay) in new[] { (session, turn), (step, stepped) })
        {
            var undone = AgentTurns.Undo(chat.Project, AgentTurns.PlanUndo(chat.Project, replay.Id));
            Assert.Equal(project.Edits.Clips.Select(clip => clip.Id), undone.Edits.Clips.Select(clip => clip.Id));
            var metric = Assert.IsType<AgentChatSession.RequestMetrics>(chat.LastRequestMetrics);
            TestContext.Current.TestOutputHelper!.WriteLine($"agent-chat-benchmark Windows connector={id} loop={metric.Loop} elapsed_ms={metric.ElapsedMs} replies={metric.Replies} " +
                $"input_tokens={metric.InputTokens ?? -1} cache_read_tokens={metric.CacheReadTokens ?? -1} cache_write_tokens={metric.CacheWriteTokens ?? -1} " +
                $"output_tokens={metric.OutputTokens ?? -1} total_tokens={metric.TotalTokens ?? -1}");
        }
        Assert.Equal(240, session.LastRequestMetrics?.InputTokens);
        Assert.Equal((calls.Count + 1) * 300, step.LastRequestMetrics?.InputTokens);
        Assert.Equal(71, session.LastRequestMetrics?.CacheReadTokens);
        Assert.Equal(id == ConnectorId.Codex ? 0 : 13, session.LastRequestMetrics?.CacheWriteTokens);
        Assert.Equal(id == ConnectorId.Codex ? 278 : 362, session.LastRequestMetrics?.TotalTokens);
        Assert.Equal(1_900, step.LastRequestMetrics?.TotalTokens);
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task ParallelClipsRunTwoLiveMcpHarnessSessionsConcurrently(ConnectorId id)
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var live = fixture["liveHarness"]!;
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var barrierDir = Path.Combine(Path.GetTempPath(), $"voxclip-mcp-barrier-{Guid.NewGuid():N}");
        Directory.CreateDirectory(barrierDir);
        try
        {
            var generationCount = 0;
            using var runner = new FixtureProcessRunner(id, Catalog(), new());
            var python = PythonPath();
            var script = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "replays",
                id == ConnectorId.Codex ? "fake-codex.py" : "fake-claude.py");
            using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
            runner.Generate = async (command, cancellation) =>
            {
                Interlocked.Increment(ref generationCount);
                var environment = new Dictionary<string, string?>(command.Environment!)
                {
                    ["VOXCLIP_PARALLEL_BARRIER_DIR"] = barrierDir,
                };
                var result = await new ProcessRunner().RunAsync(command with
                {
                    Executable = python,
                    Arguments = [script, .. command.Arguments],
                    Environment = environment,
                }, null, cancellation);
                if (result.ExitCode != 0)
                    TestContext.Current.TestOutputHelper!.WriteLine($"[parallel-mcp exit={result.ExitCode}] {result.StandardError}");
                return result;
            };
            var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(),
                processes: runner, binaryOverride: runner.BinaryPath);
            var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "default");

            var first = session.SendAsync(new(live["clip1Message"]!.GetValue<string>(), [], AgentAim.Clip(clip1)), ct);
            var deadline = DateTimeOffset.UtcNow.AddSeconds(5);
            while (!session.IsRunning && session.Status is not AgentChatSession.SessionStatus.ApprovalRequired && DateTimeOffset.UtcNow < deadline)
                await Task.Delay(10, ct);
            await session.SendAsync(new(live["clip2Message"]!.GetValue<string>(), [], AgentAim.Clip(clip2)), ct);
            await first;
            if (session.Status is AgentChatSession.SessionStatus.ApprovalRequired approval)
                await session.RespondAsync(approval.Approval, true, ct);
            await session.WaitUntilIdleAsync(ct);

            Assert.Equal(2, generationCount);
            Assert.True(File.Exists(Path.Combine(barrierDir, "clip1.ready")));
            Assert.True(File.Exists(Path.Combine(barrierDir, "clip2.ready")));
            Assert.NotEqual(
                await File.ReadAllTextAsync(Path.Combine(barrierDir, "clip1.ready"), ct),
                await File.ReadAllTextAsync(Path.Combine(barrierDir, "clip2.ready"), ct));

            var turns = session.Project.AgentThread!.Turns;
            Assert.Equal(2, turns.Count);
            Assert.All(turns, turn => Assert.Equal(AgentTurnState.Pending, turn.State));
            Assert.Equal(1.2, Assert.Single(session.Project.ClipControls, c => c.ClipId == clip1).Speed);
            Assert.Single(session.Project.ClipControls, c => c.ClipId == clip2);
        }
        finally
        {
            if (Directory.Exists(barrierDir)) Directory.Delete(barrierDir, recursive: true);
        }
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task CliNetworkFailuresHaveActionableClassification(ConnectorId id)
    {
        foreach (var marker in new[] { "API Error: Connection refused (ECONNREFUSED)", "ENETUNREACH", "EHOSTUNREACH", "Connection refused", "connect ETIMEDOUT", "getaddrinfo ENOTFOUND", "fetch failed", "error sending request for url", "dns error", "failed to lookup address information", "No route to host", "Network is unreachable", "os error 61", "os error 65", "tcp connect error" })
        {
            using var runner = new FixtureProcessRunner(id, Catalog(), new());
            runner.Override = command => command.Arguments.Contains("-p") || command.Arguments.Contains("--output-schema")
                ? new(1, "", (id == ConnectorId.Codex ? $"request to https://proxy.invalid failed: {marker}" : marker).ToLowerInvariant(), TimeSpan.Zero, false) : null;
            using var http = new HttpClient();
            var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
            var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", CancellationToken.None));
            Assert.Equal("CliNetworkUnreachable", exception.Error.Kind.ToString());
        }
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode, false)]
    [InlineData(ConnectorId.ClaudeCode, true)]
    [InlineData(ConnectorId.Codex, false)]
    [InlineData(ConnectorId.Codex, true)]
    public async Task NetworkEnvelopesAndTimeoutsKeepPrecedenceAndRedactDetails(ConnectorId id, bool timeout)
    {
        foreach (var (message, expected) in new[] {
            ("ECONNREFUSED private-network-secret " + new string('x', 240) + "\nsecond line", LlmErrorKind.CliNetworkUnreachable),
            ("fetch failed private-network-secret\nsecond line", LlmErrorKind.CliNetworkUnreachable),
            ("Not logged in ECONNREFUSED", LlmErrorKind.CliSignedOut),
            ("usage limit ECONNREFUSED", LlmErrorKind.PlanLimit),
            ("overloaded ECONNREFUSED", LlmErrorKind.Overloaded) })
        {
            using var runner = new FixtureProcessRunner(id, Catalog(), new());
            runner.Override = command =>
            {
                if (!command.Arguments.Contains("-p") && !command.Arguments.Contains("--output-schema")) return null;
                Assert.True(command.CaptureTimeoutOutput);
                if (timeout) throw new CliProcessTimeoutException("", message);
                JsonObject envelope = id == ConnectorId.ClaudeCode
                    ? new() { ["type"] = "result", ["is_error"] = true, ["result"] = message }
                    : new() { ["type"] = "turn.failed", ["error"] = new JsonObject { ["message"] = message } };
                return new(1, envelope.ToJsonString(), "", TimeSpan.Zero, false);
            };
            using var http = new HttpClient();
            var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(["private-network-secret"]), processes: runner, binaryOverride: runner.BinaryPath);
            var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", CancellationToken.None));
            Assert.Equal(expected, exception.Error.Kind);
            if (expected == LlmErrorKind.CliNetworkUnreachable)
            {
                var detail = Assert.IsType<string>(exception.Error.Reason);
                Assert.True(detail.Length <= 200);
                Assert.Contains("[REDACTED]", detail, StringComparison.Ordinal);
                Assert.DoesNotContain("private-network-secret", detail, StringComparison.Ordinal);
                Assert.DoesNotContain("\n", detail, StringComparison.Ordinal);
                Assert.DoesNotContain("second line", detail, StringComparison.Ordinal);
                var name = id == ConnectorId.ClaudeCode ? "Claude Code" : "Codex";
                Assert.Equal($"{name} couldn't reach its server from VoxClip. Check your network or proxy, then try again. Your edits are saved.", exception.Error.UserMessage);
                Assert.Equal(VoxClipErrorCode.Offline, exception.Error.Code);
            }
        }
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task NetworkMarkerCatalogAndDefaultsMatchAndTimeoutNeedsEvidence(ConnectorId id)
    {
        var catalog = Catalog();
        var cli = catalog.Provider(id)["cli"]!.AsObject();
        Assert.Equal(CliLlmAdapter.DefaultNetworkErrorMarkers, cli["networkErrorMarkers"]!.AsArray().Select(marker => marker!.GetValue<string>()));
        cli.Remove("networkErrorMarkers");
        using var runner = new FixtureProcessRunner(id, catalog, new());
        using var http = new HttpClient();
        var connector = new LlmConnector(id, catalog, http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        foreach (var (output, expected) in new[] { ("fetch failed", LlmErrorKind.Timeout), ("Working…", LlmErrorKind.Timeout), ("{\"type\":\"error\",\"message\":\"Reconnecting... (tcp connect error: Connection refused)\"}", id == ConnectorId.Codex ? LlmErrorKind.CliNetworkUnreachable : LlmErrorKind.Timeout) })
        {
            runner.Override = command => command.Arguments.Contains("-p") || command.Arguments.Contains("--output-schema")
                ? throw new CliProcessTimeoutException(output, "") : null;
            var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(catalog.TestRequest(id), "default", CancellationToken.None));
            Assert.Equal(expected, exception.Error.Kind);
        }
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task PartialStdoutTimeoutUsesOnlyTransportMessages(ConnectorId id)
    {
        const string reconnect = "Reconnecting... 1/5 (error sending request for url (http://proxy.invalid): Connection refused)";
        foreach (var (output, expected, detail) in new[] {
            ("fetch failed", LlmErrorKind.Timeout, (string?)null),
            ("""{"type":"thread.started","thread_id":"00000429-0401-0000-0000-000000000000"}""" + "\n" +
             """{"type":"item.completed","item":{"id":"429","type":"agent_message","text":"fetch failed"}}""" + "\n" +
             """{"type":"turn.completed","usage":{"input_tokens":4291,"output_tokens":401}}""", LlmErrorKind.Timeout, null),
            (new JsonObject { ["type"] = "error", ["message"] = reconnect }.ToJsonString(),
             id == ConnectorId.Codex ? LlmErrorKind.CliNetworkUnreachable : LlmErrorKind.Timeout, id == ConnectorId.Codex ? reconnect : null),
            ("""{"type":"turn.failed","error":{"message":"tcp connect error: Connection refused"},"id":"429"}""",
             id == ConnectorId.Codex ? LlmErrorKind.CliNetworkUnreachable : LlmErrorKind.Timeout, id == ConnectorId.Codex ? "tcp connect error: Connection refused" : null),
            ("""{"type":"result","is_error":false,"result":"fetch failed 401 429"}""", LlmErrorKind.Timeout, null) })
        {
            using var runner = new FixtureProcessRunner(id, Catalog(), new());
            runner.Override = command => command.Arguments.Contains("-p") || command.Arguments.Contains("--output-schema")
                ? throw new CliProcessTimeoutException(output, "") : null;
            using var http = new HttpClient();
            var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
            var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", CancellationToken.None));
            Assert.Equal(expected, exception.Error.Kind);
            if (detail is not null) Assert.Equal(detail, exception.Error.Reason);
        }
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task StderrClassificationUsesOnlySelectedLine(ConnectorId id)
    {
        foreach (var (stderr, expected, detail) in new[] {
            ("CLI usage information\nHelp: use /login for 529 troubleshooting\nECONNREFUSED", LlmErrorKind.CliNetworkUnreachable, "ECONNREFUSED"),
            ("Deprecation warning\nECONNREFUSED", LlmErrorKind.CliNetworkUnreachable, "ECONNREFUSED"),
            ("Not logged in\nECONNREFUSED", LlmErrorKind.CliSignedOut, "Not logged in"),
            ("overloaded\nECONNREFUSED", LlmErrorKind.Overloaded, "overloaded"),
            ("A harmless warning\nNot logged in", LlmErrorKind.CliFailed, "A harmless warning"),
            ("tcp connect error: http://proxy-user:proxy-pass@proxy.invalid:8080", LlmErrorKind.CliNetworkUnreachable, "tcp connect error: http://***@proxy.invalid:8080") })
        {
            using var runner = new FixtureProcessRunner(id, Catalog(), new());
            runner.Override = command => command.Arguments.Contains("-p") || command.Arguments.Contains("--output-schema")
                ? new(1, "malformed envelope", stderr, TimeSpan.Zero, false) : null;
            using var http = new HttpClient();
            var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
            var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", CancellationToken.None));
            Assert.Equal(expected, exception.Error.Kind);
            Assert.Equal(detail, exception.Error.Reason);
        }
    }

    [Fact]
    public async Task SuccessfulClaudeTextNeverClassifiesNonzeroExit()
    {
        foreach (var (stderr, expected) in new[] { ("ECONNREFUSED", LlmErrorKind.CliNetworkUnreachable), ("wrapper exited", LlmErrorKind.CliFailed), ("Not logged in", LlmErrorKind.CliSignedOut) })
        {
            using var runner = new FixtureProcessRunner(ConnectorId.ClaudeCode, Catalog(), new());
            runner.Override = command => command.Arguments.Contains("-p")
                ? new(1, """{"type":"result","is_error":false,"result":"Not logged in, 429, fetch failed","api_error_status":529}""", stderr, TimeSpan.Zero, false) : null;
            using var http = new HttpClient();
            var connector = new LlmConnector(ConnectorId.ClaudeCode, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
            var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(ConnectorId.ClaudeCode), "default", CancellationToken.None));
            Assert.Equal(expected, exception.Error.Kind);
            Assert.Equal(stderr, exception.Error.Reason);
        }
    }

    [Fact]
    public async Task CodexOfflineAndFailedRefreshNeverOfferRetiredCuratedModel()
    {
        var catalog = Catalog();
        using var processes = new FixtureProcessRunner(ConnectorId.Codex, catalog, new());
        processes.Override = request => request.Arguments.Contains("app-server") ? new(1, "", "offline", TimeSpan.Zero, false) : null;
        using var http = new HttpClient(new StubHttp((_, _, _) => throw new InvalidOperationException()));
        var connector = new LlmConnector(ConnectorId.Codex, catalog, http, new MemoryKeys(null), new Redactor(), processes: processes, binaryOverride: processes.BinaryPath);
        Assert.DoesNotContain(await connector.GetModelsAsync(false, TestContext.Current.CancellationToken), model => model.Id == "gpt-5.5");
        Assert.DoesNotContain(await connector.GetModelsAsync(true, TestContext.Current.CancellationToken), model => model.Id == "gpt-5.5");
        Assert.DoesNotContain(catalog.Provider(ConnectorId.Codex)["fallbackOrder"]!.AsArray(), model => model!.GetValue<string>() == "gpt-5.5");
    }

    [Theory]
    [InlineData("", 0, null)]
    [InlineData("Ready", 0, null)]
    [InlineData("Unknown sign-in status", 0, null)]
    [InlineData("Logged in using ChatGPT", 0, "chatgpt")]
    [InlineData("Logged in using an API key", 0, "apiKey")]
    [InlineData("API key configured - sk-proj-***ABCDE\nAuthentication is checked when you send a request.", 0, "apiKey")]
    [InlineData("Logged in using an API key - sk-***ABCDE", 0, "apiKey")]
    [InlineData("Not logged in", 1, "signedOut")]
    public async Task CodexStatusRecognizesOnlyTheDocumentedSignInMethods(string output, int exitCode, string? expected)
    {
        var catalog = Catalog();
        using var processes = new FixtureProcessRunner(ConnectorId.Codex, catalog, new());
        processes.Override = request => request.Arguments.Contains("login") ? new(exitCode, output, "", TimeSpan.Zero, false) : null;
        using var http = new HttpClient(new StubHttp((_, _, _) => throw new InvalidOperationException()));
        var connector = new LlmConnector(ConnectorId.Codex, catalog, http, new MemoryKeys(null), new Redactor(),
            processes: processes, binaryOverride: processes.BinaryPath);
        var status = await connector.GetStatusAsync(TestContext.Current.CancellationToken);
        if (expected is "chatgpt" or "apiKey")
        {
            Assert.IsType<ConnectorStatus.Ready>(status);
            Assert.Equal(expected, connector.CliDetection!.AuthMethod);
            Assert.Equal(expected == "apiKey", connector.CliDetection.UsesApiKey);
        }
        else
        {
            if (expected == "signedOut") Assert.IsType<ConnectorStatus.CliSignedOut>(status);
            else Assert.Equal("Codex stopped with an error: The CLI could not be started or its output could not be read.", Assert.IsType<ConnectorStatus.Unavailable>(status).Reason);
            Assert.Null(connector.CliDetection!.AuthMethod);
            Assert.False(connector.CliDetection.UsesApiKey);
            await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(catalog.TestRequest(ConnectorId.Codex), "default", TestContext.Current.CancellationToken));
        }
        Assert.Empty(processes.Generations);
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode, false)]
    [InlineData(ConnectorId.ClaudeCode, true)]
    [InlineData(ConnectorId.Codex, false)]
    [InlineData(ConnectorId.Codex, true)]
    public async Task DetectionAndAuthTimeoutsAreClassifiedWithoutGenerating(ConnectorId id, bool auth)
    {
        var catalog = Catalog();
        using var processes = new FixtureProcessRunner(id, catalog, new());
        processes.Override = command => command.Arguments.Contains(auth ? id == ConnectorId.ClaudeCode ? "auth" : "login" : "--version") ? throw new TimeoutException() : null;
        using var http = new HttpClient();
        var connector = new LlmConnector(id, catalog, http, new MemoryKeys(null), new Redactor(), processes: processes, binaryOverride: processes.BinaryPath);
        var status = Assert.IsType<ConnectorStatus.Unavailable>(await connector.GetStatusAsync(TestContext.Current.CancellationToken));
        var label = id == ConnectorId.ClaudeCode ? "Claude Code" : "Codex";
        Assert.Equal($"{label} stopped with an error: The CLI could not be started or its output could not be read.", status.Reason);
        var failure = await Assert.ThrowsAsync<LlmException>(() => new LlmRunner(new MemoryKeys(null), catalog, new Redactor()).RunAsync(catalog.TestRequest(id), connector, "default", TestContext.Current.CancellationToken));
        Assert.Equal(LlmErrorKind.Unavailable, failure.Error.Kind);
        Assert.Equal(VoxClipErrorCode.ProviderError, failure.Error.Code);
        Assert.EndsWith("Your edits are saved.", failure.Message, StringComparison.Ordinal);
        Assert.Empty(processes.Generations);
        Assert.All(processes.Requests, command => Assert.False(Directory.Exists(command.WorkingDirectory)));
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task CancelBeforeCliGateIsClassifiedWithoutStartingAProcess(ConnectorId id)
    {
        using var processes = new FixtureProcessRunner(id, Catalog(), new());
        using var http = new HttpClient();
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: processes, binaryOverride: processes.BinaryPath);
        using var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        var failure = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", cancellation.Token));
        Assert.Equal(LlmErrorKind.Cancelled, failure.Error.Kind);
        Assert.Empty(failure.Message);
        Assert.Empty(processes.Requests);
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task SignedOutIsAnActionableGate(ConnectorId id)
    {
        var catalog = Catalog();
        using var runner = new FixtureProcessRunner(id, catalog, new());
        runner.Override = command => command.Arguments.Contains(id == ConnectorId.ClaudeCode ? "auth" : "login") ? new(1, "Not logged in", "", TimeSpan.Zero, false) : null;
        using var http = new HttpClient();
        var connector = new LlmConnector(id, catalog, http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        Assert.IsType<ConnectorStatus.CliSignedOut>(await connector.GetStatusAsync(CancellationToken.None));
        var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(catalog.TestRequest(id), "default", CancellationToken.None));
        Assert.Equal(LlmErrorKind.CliSignedOut, exception.Error.Kind);
        Assert.Contains(id == ConnectorId.ClaudeCode ? "run claude" : "codex login", exception.Message, StringComparison.Ordinal);
        Assert.EndsWith("Your edits are saved.", exception.Message, StringComparison.Ordinal);
        Assert.Empty(runner.Generations);
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task RequiredFlagsAreCheckedWithoutGenerating(ConnectorId id)
    {
        using var runner = new FixtureProcessRunner(id, Catalog(), new JsonObject { ["supportedFlags"] = new JsonArray("--model") });
        using var http = new HttpClient();
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        Assert.IsType<ConnectorStatus.CliTooOld>(await connector.GetStatusAsync(CancellationToken.None));
        Assert.DoesNotContain(runner.Requests, command => command.Arguments.Contains("auth") || command.Arguments.Contains("login"));
        Assert.Empty(runner.Generations);
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task DetectionIsCachedButAuthIsAlwaysChecked(ConnectorId id)
    {
        using var runner = new FixtureProcessRunner(id, Catalog(), new());
        using var http = new HttpClient();
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        await connector.GetStatusAsync(CancellationToken.None);
        await connector.GetStatusAsync(CancellationToken.None);
        Assert.Single(runner.Requests, command => command.Arguments.Contains("--version"));
        Assert.Equal(2, runner.Requests.Count(command => command.Arguments.Contains(id == ConnectorId.ClaudeCode ? "auth" : "login")));
        File.AppendAllText(runner.BinaryPath, "changed");
        await connector.GetStatusAsync(CancellationToken.None);
        Assert.Equal(2, runner.Requests.Count(command => command.Arguments.Contains("--version")));
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode, "{\"type\":\"result\",\"is_error\":true,\"result\":\"Not logged in\",\"api_error_status\":401}", 1, LlmErrorKind.CliSignedOut)]
    [InlineData(ConnectorId.ClaudeCode, "{\"type\":\"result\",\"is_error\":true,\"result\":\"usage limit reached\",\"api_error_status\":429}", 1, LlmErrorKind.PlanLimit)]
    [InlineData(ConnectorId.ClaudeCode, "{\"type\":\"result\",\"is_error\":true,\"result\":\"overloaded\",\"api_error_status\":529}", 1, LlmErrorKind.Overloaded)]
    [InlineData(ConnectorId.Codex, "{\"type\":\"turn.failed\",\"error\":{\"message\":\"Unauthorized\"}}", 1, LlmErrorKind.CliSignedOut)]
    [InlineData(ConnectorId.Codex, "{\"type\":\"turn.failed\",\"error\":{\"message\":\"rate limit\"}}", 1, LlmErrorKind.RateLimited)]
    [InlineData(ConnectorId.Codex, "{\"type\":\"turn.failed\",\"error\":{\"message\":\"429 Too Many Requests\"}}", 1, LlmErrorKind.RateLimited)]
    [InlineData(ConnectorId.ClaudeCode, "{\"type\":\"result\",\"is_error\":true,\"result\":\"Try again in 5 seconds\"}", 1, LlmErrorKind.RateLimited)]
    [InlineData(ConnectorId.Codex, "{\"type\":\"error\",\"message\":\"model_not_found\"}", 1, LlmErrorKind.ModelNotFound)]
    [InlineData(ConnectorId.Codex, "{\"type\":\"turn.failed\",\"error\":{\"message\":\"context length exceeded\"}}", 1, LlmErrorKind.ContextTooLong)]
    [InlineData(ConnectorId.Codex, "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{}\"}}", 0, LlmErrorKind.CliFailed)]
    public async Task CliFailuresAreClassifiedAndCleaned(ConnectorId id, string output, int exit, LlmErrorKind kind)
    {
        using var runner = new FixtureProcessRunner(id, Catalog(), new());
        runner.Override = command => command.Arguments.Contains("-p") || command.Arguments.Contains("--output-schema") ? new(exit, output, "", TimeSpan.Zero, false) : null;
        using var http = new HttpClient();
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", CancellationToken.None));
        Assert.Equal(kind, exception.Error.Kind);
        Assert.All(runner.Requests, command => Assert.False(Directory.Exists(command.WorkingDirectory)));
    }

    /// <summary><c>cli-replies.json</c> (ai.md §4.5 and §6.8): each Claude result envelope goes through the connector, then its reply
    /// is read against the case's schema. The envelope is one strict parse of up to 512 levels; the reply, up to 64. The shared
    /// fixture runner calls this for every case.</summary>
    internal static async Task ClaudeReplyCase(string id, JsonNode input, JsonNode expected)
    {
        var connectorId = VoiceRewriteBudgetTests.Connector(input["connector"]!.GetValue<string>());
        var stdout = input["stdout"]!.GetValue<string>();
        using var runner = new FixtureProcessRunner(connectorId, Catalog(), new());
        var stderr = input["stderr"]?.GetValue<string>() ?? "";
        var requestedModel = input["model"]!.GetValue<string>();
        var runnerMode = input["mode"]?.GetValue<string>() == "runner";
        runner.Override = command =>
        {
            if (!command.Arguments.Contains("-p") && !command.Arguments.Contains("--output-schema") && !command.Arguments.Contains("app-server")) return null;
            var modelIndex = command.Arguments.ToList().IndexOf("--model");
            var generationModel = modelIndex >= 0 ? command.Arguments[modelIndex + 1] : "default";
            var output = runnerMode && generationModel != requestedModel ? input["fallbackStdout"]!.GetValue<string>() : stdout;
            return new(0, output, stderr, TimeSpan.Zero, false);
        };
        using var http = new HttpClient();
        var connector = new LlmConnector(connectorId, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        if (input["mode"]?.GetValue<string>() == "app-server")
        {
            var models = await connector.GetModelsAsync(true, TestContext.Current.CancellationToken);
            Assert.Equal(expected["models"]!.AsArray().Select(value => value!.GetValue<string>()), models.Select(model => model.Id));
            return;
        }
        var schema = input["schema"]!.DeepClone().AsObject();
        var request = new LlmRequest(runnerMode ? LlmFeature.Test : LlmFeature.VoiceRewrite, "Rewrite the source.", null, "Return the rewrite.", "voice_rewrite_proposal", schema, 512,
            Effort.Medium, TimeSpan.FromSeconds(120), "en", "cli-reply");
        string outcome;
        try
        {
            if (runnerMode)
            {
                var result = await new LlmRunner(new MemoryKeys(null), Catalog(), new Redactor())
                    .RunAsync(request, connector, requestedModel, TestContext.Current.CancellationToken);
                Assert.Equal(expected["rewrite"]!.GetValue<string>(), result.Object["rewrite"]!.GetValue<string>());
                Assert.Equal(expected["model"]!.GetValue<string>(), result.Model);
                Assert.Equal(expected["usedFallback"]!.GetValue<bool>(), result.UsedFallback);
                outcome = "reply";
            }
            else
            {
                var answer = await connector.SendAsync(request, requestedModel, TestContext.Current.CancellationToken);
                if (expected["usage"] is JsonObject expectedUsage)
                {
                    long? Count(string key) => expectedUsage[key] is { } value ? (long)LlmOutput.Number(value) : null;
                    Assert.Equal(new LlmUsage(Count("input"), Count("output"), Count("cacheRead"), Count("cacheWrite")), answer.Usage);
                }
                switch (answer.Stop)
                {
                    case StopKind.Truncated: outcome = "truncated"; break;
                    case StopKind.Refused refused: Assert.Null(refused.Category); outcome = "refused"; break;
                    default:
                        var parsed = LlmOutput.Validate(answer, schema);
                        if (parsed.Object is null) { outcome = "invalidOutput"; break; }
                        Assert.Equal(expected["rewrite"]!.GetValue<string>(), parsed.Object["rewrite"]!.GetValue<string>());
                        Assert.Equal(expected["model"]!.GetValue<string>(), answer.Model);
                        outcome = "reply";
                        break;
                }
            }
        }
        catch (LlmException exception)
        {
            if (expected["message"] is { } message) Assert.Equal(message.GetValue<string>(), exception.Error.Reason);
            outcome = exception.Error.Kind.ToString();
            outcome = char.ToLowerInvariant(outcome[0]) + outcome[1..];
        }
        var expectedOutcome = id == "claude-overload-marker-limit-status" ? "rateLimited" : expected["error"]?.GetValue<string>() ?? "reply";
        Assert.Equal(expectedOutcome, outcome);
        if (runnerMode)
        {
            var models = runner.Requests.Where(command => command.Arguments.Contains("--output-schema")).Select(command =>
            {
                var modelIndex = command.Arguments.ToList().IndexOf("--model");
                return modelIndex >= 0 ? command.Arguments[modelIndex + 1] : "default";
            });
            Assert.Equal(expected["generationModels"]!.AsArray().Select(value => value!.GetValue<string>()), models);
        }
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task CliGenerationTimeoutAndCancellationCleanWorkspaces(ConnectorId id)
    {
        using var runner = new FixtureProcessRunner(id, Catalog(), new());
        using var http = new HttpClient();
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
        runner.Override = command => command.Arguments.Contains("-p") || command.Arguments.Contains("--output-schema") ? throw new TimeoutException() : null;
        var timeout = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", CancellationToken.None));
        Assert.Equal(LlmErrorKind.Timeout, timeout.Error.Kind);
        Assert.Equal($"{Catalog().Provider(id)["label"]!.GetValue<string>()} took too long to answer. Try again, or pick a faster model. Your edits are saved.", timeout.Message);
        using var cancellation = new CancellationTokenSource();
        runner.Override = command =>
        {
            if (!command.Arguments.Contains("-p") && !command.Arguments.Contains("--output-schema")) return null;
            cancellation.Cancel(); throw new OperationCanceledException(cancellation.Token);
        };
        var cancelled = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "default", cancellation.Token));
        Assert.Equal(LlmErrorKind.Cancelled, cancelled.Error.Kind);
        Assert.Empty(cancelled.Message);
        Assert.All(runner.Requests, command => Assert.False(Directory.Exists(command.WorkingDirectory)));
    }

    [Fact]
    public async Task ProcessRunnerPreservesArgumentsStdinAndBothPipes()
    {
        RequireMac();
        var result = await new ProcessRunner().RunAsync(new("/bin/sh", new[] { "-c", "printf '%s' \"$1\"; /bin/cat; printf 'stderr-✓' >&2", "sh", "a\"b\\c\n😀" }, Path.GetTempPath(), "stdin-✓", TimeSpan.FromSeconds(10)), null, CancellationToken.None);
        Assert.Equal(0, result.ExitCode);
        Assert.Equal("a\"b\\c\n😀stdin-✓", result.StandardOutput);
        Assert.Equal("stderr-✓", result.StandardError);
        Assert.False(result.OutputTruncated);
    }

    [Fact]
    public async Task ProcessRunnerDrainsBothPipesButCapsRetainedBytes()
    {
        RequireMac();
        var result = await new ProcessRunner().RunAsync(new("/bin/sh", new[] { "-c", "awk 'BEGIN { for(i=0;i<20000;i++) {printf \"abcdefghij\"; printf \"abcdefghij\" > \"/dev/stderr\"} }'" }, Path.GetTempPath(), null, TimeSpan.FromSeconds(10), OutputLimitBytes: 1024), null, CancellationToken.None);
        Assert.Equal(0, result.ExitCode);
        Assert.Equal(1024, result.StandardOutput.Length);
        Assert.Equal(1024, result.StandardError.Length);
        Assert.True(result.OutputTruncated);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProcessRunnerKillsGrandchildren(bool cancel)
    {
        RequireMac();
        var directory = Path.Combine(Path.GetTempPath(), "voxclip-tree-test-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        var pidFile = Path.Combine(directory, "pid");
        try
        {
            using var cancellation = new CancellationTokenSource();
            var command = new ProcessRequest("/bin/sh", new[] { "-c", "trap '' TERM; /bin/sleep 45 & child=$!; printf '%s' \"$child\" > \"$1\"; wait", "sh", pidFile }, directory, null, TimeSpan.FromSeconds(cancel ? 15 : 1));
            var running = new ProcessRunner().RunAsync(command, null, cancellation.Token);
            for (var attempt = 0; !File.Exists(pidFile) && attempt < 100; attempt++) await Task.Delay(20, TestContext.Current.CancellationToken);
            Assert.True(File.Exists(pidFile));
            var pid = int.Parse(await File.ReadAllTextAsync(pidFile, TestContext.Current.CancellationToken), System.Globalization.CultureInfo.InvariantCulture);
            if (cancel) { cancellation.Cancel(); await Assert.ThrowsAnyAsync<OperationCanceledException>(() => running); }
            else await Assert.ThrowsAsync<TimeoutException>(() => running);
            var status = await new ProcessRunner().RunAsync(new("/bin/ps", new[] { "-o", "stat=", "-p", pid.ToString(System.Globalization.CultureInfo.InvariantCulture) }, directory, null, TimeSpan.FromSeconds(5)), null, CancellationToken.None);
            Assert.True(string.IsNullOrWhiteSpace(status.StandardOutput) || status.StandardOutput.TrimStart().StartsWith('Z'), "Grandchild is still running after tree termination.");
        }
        finally { Directory.Delete(directory, true); }
    }

    [Fact]
    public async Task WindowsStopKillsGrandchildSpawnedAtLaunch()
    {
        if (!OperatingSystem.IsWindows()) Assert.Skip("Windows Job Object verification requires Windows.");
        var ct = TestContext.Current.CancellationToken;
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var spawned = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        var command = new ProcessRequest(PythonPath(), ["-c", """
            import subprocess, sys
            child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(20)'],
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            print(child.pid, flush=True)
            child.wait()
            """], Path.GetTempPath(), null, TimeSpan.FromSeconds(15))
        {
            OnOutputLine = line =>
            {
                if (int.TryParse(line.Span, out var pid)) spawned.TrySetResult(pid);
                return ValueTask.CompletedTask;
            }
        };
        var running = new ProcessRunner().RunAsync(command, null, cancellation.Token);
        System.Diagnostics.Process? grandchild = null;
        try
        {
            grandchild = System.Diagnostics.Process.GetProcessById(await spawned.Task.WaitAsync(TimeSpan.FromSeconds(10), ct));
            cancellation.Cancel();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => running);
            await grandchild.WaitForExitAsync(ct).WaitAsync(TimeSpan.FromSeconds(3), ct);
        }
        finally
        {
            cancellation.Cancel();
            if (grandchild is not null)
            {
                try { if (!grandchild.HasExited) grandchild.Kill(); }
                finally { grandchild.Dispose(); }
            }
            try { await running; } catch (OperationCanceledException) { }
        }
    }

    [Fact]
    public async Task WindowsStopDrainsPipesWhileUnrelatedProcessKeepsRunning()
    {
        if (!OperatingSystem.IsWindows()) Assert.Skip("Windows handle inheritance verification requires Windows.");
        var ct = TestContext.Current.CancellationToken;
        var python = PythonPath();
        var preparing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var releaseLaunch = new ManualResetEventSlim();
        string[] idleScript = ["-I", "-S", "-c", "import time; time.sleep(20)"];
        var arguments = new GatedArguments(idleScript, () =>
        {
            preparing.SetResult();
            if (!releaseLaunch.Wait(TimeSpan.FromSeconds(10), ct)) throw new TimeoutException("The concurrent launch did not finish setup.");
        });
        var request = new ProcessRequest(python, arguments, Path.GetTempPath(), null, TimeSpan.FromSeconds(15));
        var startInfo = new ProcessStartInfo(python) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
        foreach (var argument in idleScript) startInfo.ArgumentList.Add(argument);
        using var unrelated = new System.Diagnostics.Process { StartInfo = startInfo };
        var launch = Task.Run(() => ProcessRunner.StartChild(request), ct);
        var started = false;
        try
        {
            await preparing.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
            started = unrelated.Start();
            Assert.True(started);
            releaseLaunch.Set();
            var child = await launch;
            var stdout = child.Output.ReadAsync(new byte[1], CancellationToken.None).AsTask();
            var stderr = child.Error.ReadAsync(new byte[1], CancellationToken.None).AsTask();
            await child.StopAsync();
            Assert.Equal(new[] { 0, 0 }, await Task.WhenAll(stdout, stderr).WaitAsync(TimeSpan.FromSeconds(1), ct));
            Assert.False(unrelated.HasExited);
        }
        finally
        {
            releaseLaunch.Set();
            try
            {
                if (started && !unrelated.HasExited)
                {
                    unrelated.Kill(entireProcessTree: true);
                    await unrelated.WaitForExitAsync(CancellationToken.None).WaitAsync(TimeSpan.FromSeconds(5), CancellationToken.None);
                }
            }
            finally { using var child = await launch; }
        }
    }

    private sealed class GatedArguments(string[] arguments, Action onEnumerate) : IReadOnlyList<string>
    {
        public int Count => arguments.Length;
        public string this[int index] => arguments[index];

        public IEnumerator<string> GetEnumerator()
        {
            onEnumerate();
            return ((IEnumerable<string>)arguments).GetEnumerator();
        }

        System.Collections.IEnumerator System.Collections.IEnumerable.GetEnumerator() => GetEnumerator();
    }

    internal static FixtureProcessRunner RevisionScopeRunner()
    {
        var runner = new FixtureProcessRunner(ConnectorId.ClaudeCode, Catalog(), new());
        var script = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "replays", "fake-claude.py");
        runner.Generate = (command, cancellation) => new ProcessRunner().RunAsync(command with
            { Executable = PythonPath(), Arguments = [script, .. command.Arguments] }, null, cancellation);
        return runner;
    }

    /// <summary>P5/Q7: a CLI session reserves its history row when it is admitted, so two clips can't claim the chat's last free
    /// row.</summary>
    [Fact]
    public async Task TwoCliSessionsCantClaimTheSameLastFreeRow()
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-session.json"))!;
        var message = fixture["message"]!.GetValue<string>();
        // The fixture runner reports a plan seat, so neither request is saved as queued before it starts.
        using var runner = new FixtureProcessRunner(ConnectorId.ClaudeCode, Catalog(), new JsonObject());
        var childPath = Path.Combine(Path.GetDirectoryName(runner.BinaryPath)!, "fixture-child.pid");
        var python = PythonPath();
        var script = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "replays", "fake-claude.py");
        var firstStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var generations = 0;
        runner.Generate = async (command, cancellation) =>
        {
            // The first session holds before its first tool call while the second clip's request is admitted.
            if (Interlocked.Increment(ref generations) == 1)
            {
                firstStarted.TrySetResult();
                await release.Task.WaitAsync(cancellation);
            }
            var environment = new Dictionary<string, string?>(command.Environment!) { ["VOXCLIP_FAKE_CHILD_PID_FILE"] = childPath };
            return await new ProcessRunner().RunAsync(command with
                { Executable = python, Arguments = [script, .. command.Arguments], Environment = environment }, null, cancellation);
        };
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        var connector = new LlmConnector(ConnectorId.ClaudeCode, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner,
            binaryOverride: runner.BinaryPath);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var clips = project.Edits.Clips.Select(clip => clip.Id).ToArray();
        Assert.True(clips.Length >= 2);
        // 199 rows the history must keep: one row is free.
        var earlier = Enumerable.Range(1, 199).Select(index => new AgentTurn($"t{index}", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch,
            new($"Earlier request {index}", []), "claude-code", "fixture", "", [], AgentTurnState.Pending, [], [], [])).ToArray();
        project = project with { AgentThread = new AgentThread($"agent-{project.Id}", AgentMode.Propose, earlier) };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "default");
        var first = session.SendAsync(new(message, [], AgentAim.Clip(clips[0])), ct);
        await firstStarted.Task.WaitAsync(TimeSpan.FromSeconds(20), ct);

        await session.SendAsync(new("Tighten the other clip", [], AgentAim.Clip(clips[1])), ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var refused = new List<AgentChatSession.RefusedRequest>();
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (refused.Count == 0 && Volatile.Read(ref generations) == 1 && DateTime.UtcNow < deadline)
        {
            refused.AddRange(session.TakeRefusedRequests());
            await Task.Delay(10, ct);
        }
        release.TrySetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(30), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(30), ct);
        refused.AddRange(session.TakeRefusedRequests());
        // The second request is refused with the full-chat reason before it is sent, so the app restores or quotes it.
        Assert.Equal(["Tighten the other clip"], refused.Select(item => item.Request.Text));
        Assert.Equal([AgentChatSession.ChatFullReason], refused.Select(item => item.Reason));
        Assert.Equal(1, Volatile.Read(ref generations));
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten the other clip");
        session.Close();
    }

    /// <summary>#112: a steer sent while a CLI session runs never reaches it once the creator stops; it comes back on the
    /// composer line.</summary>
    [Fact]
    public async Task AStopHandsBackASteerTheCliSessionNeverGot()
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-session.json"))!;
        var message = fixture["message"]!.GetValue<string>();
        using var runner = new FixtureProcessRunner(ConnectorId.ClaudeCode, Catalog(), new JsonObject());
        var childPath = Path.Combine(Path.GetDirectoryName(runner.BinaryPath)!, "fixture-child.pid");
        var python = PythonPath();
        var script = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "replays", "fake-claude.py");
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var generations = 0;
        runner.Generate = async (command, cancellation) =>
        {
            // The session holds before its first tool call while the creator steers and then stops.
            Interlocked.Increment(ref generations);
            started.TrySetResult();
            await release.Task.WaitAsync(cancellation).ContinueWith(_ => { }, TaskScheduler.Default);
            var environment = new Dictionary<string, string?>(command.Environment!) { ["VOXCLIP_FAKE_CHILD_PID_FILE"] = childPath };
            return await new ProcessRunner().RunAsync(command with
                { Executable = python, Arguments = [script, .. command.Arguments], Environment = environment }, null, cancellation);
        };
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        var connector = new LlmConnector(ConnectorId.ClaudeCode, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner,
            binaryOverride: runner.BinaryPath);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var clip = project.Edits.Clips[0].Id;
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "default");
        var first = session.SendAsync(new(message, [], AgentAim.Clip(clip)), ct);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(20), ct);

        Assert.Null(await session.SteerAsync(new("Keep the pause", [], AgentAim.Clip(clip)), ct));
        session.Stop();
        release.TrySetResult();
        try { await first.WaitAsync(TimeSpan.FromSeconds(30), ct); } catch (OperationCanceledException) when (!ct.IsCancellationRequested) { }
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(30), ct);
        var refused = session.TakeRefusedRequests();
        Assert.Equal(["Keep the pause"], refused.Select(item => item.Request.Text));
        Assert.Equal([AgentChatSession.StoppedBeforeSentReason], refused.Select(item => item.Reason));
        Assert.Equal(1, Volatile.Read(ref generations));
        session.Close();
    }

    /// <summary>A Claude Code connector whose sessions replay the shared fake, with a hook at each session's start (r19 W1).
    /// </summary>
    private static (LlmConnector Connector, IDisposable Owned) FakeClaude(Func<int, Task> onStart)
    {
        var runner = new FixtureProcessRunner(ConnectorId.ClaudeCode, Catalog(), new JsonObject());
        var python = PythonPath();
        var script = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "replays", "fake-claude.py");
        var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        var generation = 0;
        runner.Generate = async (command, cancellation) =>
        {
            await onStart(Interlocked.Increment(ref generation));
            return await new ProcessRunner().RunAsync(command with { Executable = python, Arguments = [script, .. command.Arguments] }, null,
                cancellation);
        };
        var connector = new LlmConnector(ConnectorId.ClaudeCode, Catalog(), http, new MemoryKeys(null), new Redactor(), processes: runner,
            binaryOverride: runner.BinaryPath);
        return (connector, new Owned(runner, http));
    }

    private sealed class Owned(params IDisposable[] items) : IDisposable
    {
        public void Dispose() { foreach (var item in items) item.Dispose(); }
    }

    private static async Task SendApprovedAsync(AgentChatSession session, AgentRequest request, CancellationToken ct)
    {
        await session.SendAsync(request, ct);
        if (session.Status is AgentChatSession.SessionStatus.ApprovalRequired approval) await session.RespondAsync(approval.Approval, true, ct);
    }

    /// <summary>r19 W1 (AIM1, U1, Astra-W1): a steer accepted while a Claude Code session runs stays pending, since the
    /// session gets its steers only at its start. Whether the session reads the clips and asks, or is stopped while it decodes
    /// a frame, the steer is quoted, the session's row keeps the clip it went out with, and the other clip's open question
    /// stays answerable.</summary>
    [Theory]
    [InlineData("steered")]
    [InlineData("framed")]
    public async Task ASteerPendingInASessionNeverMovesItsRow(string name)
    {
        var ct = TestContext.Current.CancellationToken;
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-steer-pending.json"))!;
        static AgentRequest Request(JsonNode node) =>
            new((node["message"] ?? node["text"])!.GetValue<string>(), [], node["aim"].Deserialize<AgentAim>(JsonSerializerOptions.Web));
        var ask = Request(replay["ask"]!);
        var asking = Request(replay[name]!);
        var steer = Request(replay["steer"]!);
        AgentChatSession session = null!;
        // The asking session's own start: the steer is accepted after it has its request.
        var (connector, owned) = FakeClaude(async generation => { if (generation == 2) await session.SteerAsync(steer, ct); });
        using var _ = owned;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        // A frame read reaches its decode only with the source video on disk.
        var source = new FileInfo(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "media", "counter-1080p.mp4"));
        var key = await new ProjectStore().ComputeContentKeyAsync(source.FullName, null, ct);
        project = project with { Media = project.Media with { Source = project.Media.Source with
            { AbsolutePath = source.FullName, SizeBytes = source.Length, ContentKey = key } } };
        var decoding = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "default", decodeFrames: (_, _, token) =>
        {
            decoding.TrySetResult();
            token.WaitHandle.WaitOne(TimeSpan.FromSeconds(30));
            token.ThrowIfCancellationRequested();
            return [];
        });
        var notices = new QuotedRequests(session, joined: false);
        await SendApprovedAsync(session, ask, ct);
        var card = Assert.Single(session.OpenQuestions);
        Assert.Equal(new AgentChatScope.Clip(ask.Aim!.ClipId!), card.Scope);
        var sending = SendApprovedAsync(session, asking, ct);
        if (name == "framed")
        {
            await decoding.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
            session.Stop();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(20), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal([steer.Text], notices);
        var row = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == asking.Text);
        Assert.Equal(asking.Aim, row.Request.Aim);
        Assert.Equal(name == "framed" ? AgentTurnState.Stopped : AgentTurnState.Kept, row.State);
        Assert.Contains(session.OpenQuestions, open => open.Turn == card.Turn);
        Assert.False(session.HasRunningRequests(card.Scope) || session.HasWaitingRequests(card.Scope));
        if (name == "steered")
            Assert.Contains(session.OpenQuestions, open => open.Turn != card.Turn && open.Scope == new AgentChatScope.Clip(asking.Aim!.ClipId!));
        session.Close();
    }

    /// <summary>r19 (U5): a Claude Code request whose tool host can't start listening fails before its connector. Its failed
    /// row stays, Claude Code never runs, and after the creator switches to another agent, that agent's whole prompt leaves
    /// the failed request's text out.</summary>
    [Fact]
    public async Task AHarnessWhoseListenerCantStartNeverSendsItsTextToTheNextAgent()
    {
        var ct = TestContext.Current.CancellationToken;
        var runs = 0;
        var (claude, owned) = FakeClaude(_ => { Interlocked.Increment(ref runs); return Task.CompletedTask; });
        using var _ = owned;
        var other = new ScriptedConnector([JsonNode.Parse("""{"say":"Tightened.","calls":[],"done":true}""")], ConnectorId.Codex, "plan");
        AgentChatProvision current = new AgentChatProvision.Bound(new(ConnectorId.ClaudeCode, "default"), claude);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, () => current)
        {
            StartingToolHost = _ => Task.FromException(new SocketException((int)SocketError.AddressAlreadyInUse)),
        };
        const string failedText = "Blur the logo in the corner.";
        await SendApprovedAsync(session, new(failedText, []), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        session.StartingToolHost = null;
        Assert.Equal(0, Volatile.Read(ref runs));
        Assert.Equal(AgentTurnState.Failed, session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == failedText).State);
        current = new AgentChatProvision.Bound(new(ConnectorId.Codex, "fixture"), other);
        await session.SendAsync(new("Tighten the ending.", []), ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var sent = Assert.Single(other.Requests).Instruction;
        Assert.Contains("Tighten the ending.", sent, StringComparison.Ordinal);
        Assert.DoesNotContain(failedText, sent, StringComparison.Ordinal);
        Assert.Equal(AgentTurnState.Failed, session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == failedText).State);
        Assert.Equal(0, Volatile.Read(ref runs));
    }

    /// <summary>r19 W1 (U3): a marked request whose frame is cut while its picture is taken goes out as its clip. When Claude
    /// Code then can't reach VoxClip's tools, the failed row keeps the hand edit logged on it and says the clip it went out
    /// with, not the mark its first checkpoint held.</summary>
    [Fact]
    public async Task ASessionThatCantReachItsToolsSavesTheClipItWentOutWith()
    {
        var ct = TestContext.Current.CancellationToken;
        var mark = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var marked = mark["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var cutClip = mark["cut"]!["clipId"]!.GetValue<string>();
        var startWord = mark["cut"]!["startWordId"]!.GetValue<string>();
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/harness-session.json"))!;
        var message = fixture["noConnection"]!["message"]!.GetValue<string>();
        var error = fixture["noConnection"]!["error"]!.GetValue<string>();
        var (connector, owned) = FakeClaude(_ => Task.CompletedTask);
        using var _ = owned;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "default");
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        session.MarkedFrame = async (_, token) =>
        {
            framing.TrySetResult();
            await framed.Task.WaitAsync(token);
            return new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        };
        var sending = SendApprovedAsync(session, new(message, [], marked.Aim), ct);
        try
        {
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
            // The marked word is cut while the picture is taken, and the edit is logged on the running row.
            var current = session.Project;
            var thread = current.AgentThread!;
            var hand = new AgentEvent(AgentEventKind.Hand, "Cut word", "Clip 1", DateTimeOffset.UtcNow);
            session.UpdateProject(current with
            {
                Edits = current.Edits with { Clips = current.Edits.Clips.Select(clip => clip.Id == cutClip ? clip with { StartWordId = startWord } : clip).ToArray() },
                AgentThread = thread with { Turns = thread.Turns.Select(turn => turn.State == AgentTurnState.Running
                    ? turn with { Events = [.. turn.Events, hand] } : turn).ToArray() },
            });
        }
        finally { framed.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(20), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal(new AgentChatSession.SessionStatus.Failed(error), session.Status);
        var row = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == message);
        Assert.Equal(AgentTurnState.Failed, row.State);
        Assert.Equal(AgentAim.Clip(cutClip), row.Request.Aim);
        Assert.Equal(["Cut word"], row.Events.Select(item => item.UndoName));
        session.Close();
    }

    private static string PythonPath()
    {
        var executable = OperatingSystem.IsWindows() ? "python.exe" : "python3";
        return Assert.IsType<string>((Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator)
            .Where(directory => Path.IsPathFullyQualified(directory.Trim('"')) && !directory.Contains("WindowsApps", StringComparison.OrdinalIgnoreCase))
            .Select(directory => Path.Combine(directory.Trim('"'), executable)).FirstOrDefault(File.Exists));
    }

    [Theory]
    [InlineData("CLAUDE_CONFIG_DIR")]
    [InlineData("CODEX_HOME")]
    [InlineData("ANTHROPIC_API_KEY")]
    [InlineData("OPENAI_API_KEY")]
    [InlineData("ANTHROPIC_AUTH_TOKEN")]
    [InlineData("CLAUDE_CODE_OAUTH_TOKEN")]
    [InlineData("CODEX_API_KEY")]
    [InlineData("CODEX_ACCESS_TOKEN")]
    public async Task ProcessRunnerRejectsAuthenticationOverrides(string name)
    {
        var executable = OperatingSystem.IsWindows() ? Path.Combine(Environment.SystemDirectory, "where.exe") : "/bin/echo";
        var exception = await Assert.ThrowsAsync<ArgumentException>(() => new ProcessRunner().RunAsync(new(executable, [], Path.GetTempPath(), null, TimeSpan.FromSeconds(1), new Dictionary<string, string?> { [name] = "not-a-credential" }), null, CancellationToken.None));
        Assert.StartsWith("CLI authentication environment must be inherited unchanged.", exception.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task AppServerFirstResponseDecides(bool malformedFirst, bool floatingId)
    {
        RequireMac();
        var initializationId = floatingId ? "1.0" : "1";
        var modelId = floatingId ? "2.0" : "2";
        var validResult = "{\"data\":[]}";
        var malformedResult = "\"not an object\"";
        var firstResult = malformedFirst ? malformedResult : validResult;
        var secondResult = malformedFirst ? validResult : malformedResult;
        var script = $"IFS= read -r init; printf '%s\\n' '{{\"id\":{initializationId},\"result\":{{}}}}'; IFS= read -r ready; IFS= read -r list; printf '%s\\n' '{{\"id\":{modelId},\"result\":{firstResult}}}' '{{\"id\":2,\"result\":{secondResult}}}'; /bin/sleep 45";
        var request = new ProcessRequest("/bin/sh", ["-c", script], Path.GetTempPath(), "initialize\ninitialized\nmodel/list\n", TimeSpan.FromSeconds(10));
        var result = await ((IAppServerRunner)new ProcessRunner()).RunAppServerAsync(request, TestContext.Current.CancellationToken);
        var responses = result.StandardOutput.Split('\n').Select(line => LlmOutput.Envelope(line)).OfType<JsonObject>()
            .Where(response => LlmOutput.CliInteger(response["id"]) == 2);
        var response = Assert.Single(responses);
        Assert.Equal(malformedFirst, response["result"] is JsonValue);
        Assert.True(result.Elapsed < TimeSpan.FromSeconds(5));
    }

    [Fact]
    public async Task AppServerIgnoresDuplicateInitializationResponse()
    {
        RequireMac();
        var script = "IFS= read -r init; printf '%s\\n' '{\"id\":1,\"result\":{}}' '{\"id\":1.0,\"error\":{\"message\":\"ignored duplicate\"}}'; IFS= read -r ready; IFS= read -r list; printf '%s\\n' '{\"id\":2,\"result\":{\"data\":[]}}'; /bin/sleep 45";
        var request = new ProcessRequest("/bin/sh", ["-c", script], Path.GetTempPath(), "initialize\ninitialized\nmodel/list\n", TimeSpan.FromSeconds(10));
        var result = await ((IAppServerRunner)new ProcessRunner()).RunAppServerAsync(request, TestContext.Current.CancellationToken);
        Assert.Contains("\"id\":2", result.StandardOutput, StringComparison.Ordinal);
    }

    [Fact]
    public async Task AppServerWaitsForInitializeBeforeModelList()
    {
        RequireMac();
        var script = "IFS= read -r init; printf '%s\\n' '{\"id\":1,\"result\":{}}'; IFS= read -r ready; IFS= read -r list; case \"$ready\" in *initialized*) ;; *) exit 5;; esac; printf '%s\\n' '{\"id\":2,\"result\":{\"data\":[]}}'; /bin/sleep 45";
        var request = new ProcessRequest("/bin/sh", new[] { "-c", script }, Path.GetTempPath(), "{\"id\":1,\"method\":\"initialize\"}\n{\"method\":\"initialized\"}\n{\"id\":2,\"method\":\"model/list\"}\n", TimeSpan.FromSeconds(10));
        var result = await ((IAppServerRunner)new ProcessRunner()).RunAppServerAsync(request, CancellationToken.None);
        Assert.Contains("\"id\":2", result.StandardOutput, StringComparison.Ordinal);
    }

    private static void RequireMac() { if (!OperatingSystem.IsMacOS()) Assert.Skip("Native POSIX process-group verification runs on macOS; Windows Job Object verification runs on the Windows VM."); }
}
