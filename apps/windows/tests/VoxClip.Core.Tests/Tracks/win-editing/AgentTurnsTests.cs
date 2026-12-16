using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class AgentTurnsTests
{
    private static readonly DateTimeOffset At = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);

    [Fact]
    public void ReviewFieldsSurviveProjectRoundTrip()
    {
        var source = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "pending-turn.voxclip"));
        foreach (var item in Cases("review-wire-cases.json"))
        {
            var document = JsonNode.Parse(source)!;
            var turn = document["agentThread"]!["turns"]![0]!;
            turn["state"] = item["state"]!.DeepClone();
            var fields = item["fields"]!.AsObject();
            foreach (var field in fields) turn["changes"]![0]![field.Key] = field.Value?.DeepClone();
            var project = ProjectSerialization.Deserialize(document.ToJsonString());
            var saved = JsonNode.Parse(ProjectSerialization.Serialize(project))!;
            var change = saved["agentThread"]!["turns"]![0]!["changes"]![0]!;
            foreach (var field in fields) Assert.True(JsonNode.DeepEquals(field.Value, change[field.Key]), $"{item["name"]}: {field.Key}");
        }
    }

    [Fact]
    public void SharedPatchCases()
    {
        var basis = Basis();
        foreach (var fixture in Cases("patch-cases.json"))
        {
            var before = fixture["before"] is { } overrides ? Setting(overrides, basis) : basis;
            var after = Setting(fixture["after"]!, before);
            var change = AgentTurns.Change(before, after, "change", Text(fixture, "name"), "Edit clip");
            var actual = change is null ? new JsonArray() : JsonSerializer.SerializeToNode(before with {
                AgentThread = new("th-test", AgentMode.Propose, [Turn("t1", [change])]) }, ProjectJsonContext.Default.Project)!["agentThread"]!["turns"]![0]!["changes"]![0]!["patch"];
            Assert.True(JsonNode.DeepEquals(fixture["patch"], actual), $"{fixture["name"]}: {actual}");
            if (change is null) continue;
            var recorded = Record("t1", [change], after);
            var undone = AgentTurns.Undo(recorded, AgentTurns.PlanUndo(recorded, "t1", "change"));
            Assert.Equal(EditingBytes(before), EditingBytes(undone));
            Assert.Equal(EditingBytes(after), EditingBytes(AgentTurns.Redo(undone, "t1", "change")));
        }
    }

    [Fact]
    public void SharedUndoCases()
    {
        var basis = Basis();
        foreach (var fixture in Cases("undo-cases.json"))
        {
            var project = basis;
            foreach (var turn in Items(fixture, "turns"))
            {
                var changes = new List<AgentChange>();
                foreach (var edit in Items(turn, "changes"))
                {
                    var after = Setting(edit["set"]!, project);
                    var id = Text(edit, "id");
                    changes.Add(Assert.IsType<AgentChange>(AgentTurns.Change(project, after, id, id, id)));
                    project = after;
                }
                project = Record(Text(turn, "id"), changes, project);
                if (turn["hand"] is { } hand) project = AgentTurns.LogHandEdit(project, Setting(hand["set"]!, project), "Hand edit", Text(hand, "target"), At);
            }
            if (fixture["unlogged"] is { } unlogged) project = Setting(unlogged, project);
            var wire = ProjectSerialization.Serialize(project);
            project = ProjectSerialization.Deserialize(wire);
            Assert.Equal(wire, ProjectSerialization.Serialize(project));
            var turnId = Text(fixture, "turnId");
            var changeId = fixture["changeId"]?.GetValue<string>();
            var plan = AgentTurns.PlanUndo(project, turnId, changeId);
            Assert.Equal(Strings(fixture, "dependants"), plan.Dependants.Select(item => item.ChangeId ?? item.Target));
            Assert.Equal(Strings(fixture, "conflicts"), plan.ConflictingPaths);
            if (Strings(fixture, "dependants").Any() || Strings(fixture, "conflicts").Any())
                Assert.Equal(AgentTurnError.ConfirmationRequired, Assert.Throws<AgentTurnException>(() => AgentTurns.Undo(project, plan)).Error);
            if (fixture["changedAfterPlan"] is { } changed)
            {
                var updated = Setting(changed, project);
                Assert.Equal(AgentTurnError.StalePlan, Assert.Throws<AgentTurnException>(() => AgentTurns.Undo(updated, plan, confirmed: true)).Error);
                var refreshed = AgentTurns.PlanUndo(updated, turnId, changeId);
                Assert.True(refreshed.RequiresConfirmation);
                Assert.False(refreshed.Matches(plan));
            }
            var undone = AgentTurns.Undo(project, plan, confirmed: plan.RequiresConfirmation);
            Assert.Equal(Strings(fixture, "states"), undone.AgentThread!.Turns.Select(turn => JsonNamingPolicy.CamelCase.ConvertName(turn.State.ToString())));
            Assert.All(undone.AgentThread.Turns, turn => Assert.Empty(turn.Events));
            Assert.Equal(EditingBytes(Setting(fixture["expected"]!, basis)), EditingBytes(undone));
            if (fixture["redo"]?.GetValue<bool>() == true && changeId is not null)
                Assert.Equal(wire, ProjectSerialization.Serialize(AgentTurns.Redo(undone, turnId, changeId)));
        }
    }

    [Fact]
    public void RevisionRetainsTheOriginalBeforeValueAndKeepDoesNotEdit()
    {
        var basis = Basis();
        var first = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, basis);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(basis, first, "style", "Style", "Style"));
        var pending = Record("t1", [change], first);
        var proposed = Setting(JsonNode.Parse("""{"captions":{"styleId":"vox-bold"}}""")!, pending);
        var revised = AgentTurns.Revise(pending, proposed, "t1", "follow-up", "style", "Style", "Style");
        Assert.Equal("follow-up", Assert.Single(revised.AgentThread!.Turns).RevisionOf);
        var kept = AgentTurns.KeepAll(revised);
        Assert.Equal(AgentTurnState.Kept, Assert.Single(kept.AgentThread!.Turns).State);
        Assert.Equal(EditingBytes(revised), EditingBytes(kept));
        Assert.Equal(AgentTurnError.NotPending, Assert.Throws<AgentTurnException>(() =>
            AgentTurns.Revise(kept, proposed, "t1", "another", "style", "Style", "Style")).Error);
        Assert.Equal(EditingBytes(basis), EditingBytes(AgentTurns.Undo(kept, AgentTurns.PlanUndo(kept, "t1"))));
    }

    [Fact]
    public void KeepPrunesTheThirtyFirstKeptCheckpointButNeverAPendingOne()
    {
        var before = Basis();
        var after = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, before);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(before, after, "style", "Style", "Style"));
        var project = Record("pending", [change], after);
        for (var index = 1; index <= 31; index++) project = AgentTurns.Keep(Record($"kept-{index}", [change], project), $"kept-{index}");
        Assert.Single(project.AgentThread!.Turns[0].Changes[0].Patch);
        Assert.Empty(project.AgentThread.Turns[1].Changes[0].Patch);
        Assert.Equal("Changed the edit", project.AgentThread.Turns[1].Summary);
        Assert.Single(project.AgentThread.Turns[2].Changes[0].Patch);
        var error = Assert.Throws<AgentTurnException>(() => AgentTurns.PlanUndo(project, "kept-1"));
        Assert.Equal(AgentTurnError.Unavailable, error.Error);
        Assert.Equal(AgentTurns.PrunedReason, error.Message);
    }

    // A stopped row with a kept change and a few steps, as a Resume finds it.
    private static AgentTurn ResumingRow(AgentChange change) => Turn("resuming", [change]) with
    {
        Request = new("Tighten the intro", []),
        Summary = "Tightened the intro",
        State = AgentTurnState.Stopped,
        WasKept = true,
        Steps = [new("read_clip", true, "Read the intro", 12)],
    };

    private static readonly HashSet<string> Pinned = new(StringComparer.Ordinal) { "resuming" };

    [Fact]
    public void KeptCheckpointPressureNeverPrunesAPinnedRow()
    {
        var before = Basis();
        var after = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, before);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(before, after, "style", "Style", "Style"));
        var project = AgentTurns.Record(ResumingRow(change), after, "th-test");
        for (var index = 1; index <= 30; index++)
            project = AgentTurns.Record(Turn($"kept-{index}", [change]) with { State = AgentTurnState.Kept, WasKept = true }, project, "th-test", Pinned);
        var resuming = project.AgentThread!.Turns.Single(turn => turn.Id == "resuming");
        Assert.Equal(change.Patch.Count, resuming.Changes[0].Patch.Count);
        Assert.Single(resuming.Steps);
        // The oldest unpinned kept row is pruned instead.
        Assert.Empty(project.AgentThread.Turns.Single(turn => turn.Id == "kept-1").Changes[0].Patch);
    }

    /// <summary>r16 (decision 6): every decision that settles the thread passes the rows a run holds, so count pressure prunes
    /// the oldest unpinned kept row and never a pinned one: KeepChange's redirect to ChooseAlternate, ChooseAlternate itself
    /// and Claude mode's KeepVersions.</summary>
    [Theory]
    [InlineData("KeepChange")]
    [InlineData("ChooseAlternate")]
    [InlineData("KeepVersions")]
    public void ADecisionAtTheKeptCapNeverPrunesAPinnedRow(string path)
    {
        var before = Basis();
        var after = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, before);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(before, after, "style", "Style", "Style"));
        var project = AgentTurns.Record(ResumingRow(change), after, "th-test");
        for (var index = 1; index <= 29; index++)
            project = AgentTurns.Record(Turn($"kept-{index}", [change]) with { State = AgentTurnState.Kept, WasKept = true }, project, "th-test", Pinned);
        var versioned = change with
        {
            Alternates = [new("A", "Version A", change.Patch), new("B", "Version B", change.Patch)],
            ChosenAlternate = "A",
        };
        project = AgentTurns.Record(Turn("pending", [versioned]), project, "th-test", Pinned);
        Assert.Equal(change.Patch.Count, project.AgentThread!.Turns.Single(turn => turn.Id == "kept-1").Changes[0].Patch.Count);

        var decided = path switch
        {
            "KeepChange" => AgentTurns.KeepChange(project, "pending", "style", pinned: Pinned),
            "ChooseAlternate" => AgentTurns.ChooseAlternate(project, "pending", "style", "A", pinned: Pinned),
            _ => AgentTurns.KeepVersions(project, "pending", "style", Pinned),
        };
        var resuming = decided.AgentThread!.Turns.Single(turn => turn.Id == "resuming");
        Assert.Equal(change.Patch.Count, resuming.Changes[0].Patch.Count);
        Assert.Single(resuming.Steps);
        Assert.Empty(decided.AgentThread.Turns.Single(turn => turn.Id == "kept-1").Changes[0].Patch);
    }

    [Fact]
    public void BytePressureNeverClearsAPinnedRowsStepsOrPatches()
    {
        var before = Basis();
        var after = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, before);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(before, after, "style", "Style", "Style"));
        var project = AgentTurns.Record(ResumingRow(change), after, "th-test");
        var digest = string.Concat(Enumerable.Repeat("Checked the pacing of the intro. ", 1_200));
        for (var index = 1; index <= 3; index++)
        {
            var steps = Enumerable.Range(0, 24).Select(step => new AgentStep("read_clip", true, $"{index}-{step} {digest}", 5)).ToArray();
            project = AgentTurns.Record(Turn($"filler-{index}", [change]) with { State = AgentTurnState.Kept, Steps = steps }, project, "th-test", Pinned);
        }
        var resuming = project.AgentThread!.Turns.Single(turn => turn.Id == "resuming");
        Assert.Single(resuming.Steps);
        Assert.Equal(change.Patch.Count, resuming.Changes[0].Patch.Count);
        Assert.Empty(project.AgentThread.Turns.Single(turn => turn.Id == "filler-1").Steps);
    }

    /// <summary>Replays the shared receipt-eviction vector (#112): count eviction never evicts a row that holds a
    /// purchase.</summary>
    [Fact]
    public void CountEvictionNeverEvictsARowThatHoldsAPurchase()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/receipt-eviction.json"))!;
        var undoName = vector["boughtUndoName"]!.GetValue<string>();
        var cases = vector["cases"]!.AsArray();
        Assert.True(cases.Count >= 3);
        foreach (var testCase in cases)
        {
            var name = testCase!["name"]!.GetValue<string>();
            AgentTurn Row(string id, AgentTurnState state) => Turn(id, []) with
            {
                Request = new($"Tighten {id}", [], null), State = state, CompletedAt = state == AgentTurnState.Kept ? At : null,
            };
            var rows = testCase["rows"]!.AsArray().Select(row =>
            {
                var kept = Row(row!["id"]!.GetValue<string>(), AgentTurnState.Kept);
                return row["bought"]?.GetValue<bool>() == true ? kept with { Events = [new(AgentEventKind.Bought, undoName, "music", At)] } : kept;
            }).ToList();
            var bought = rows.Count(row => row.Events.Count > 0);
            rows.AddRange(Enumerable.Range(0, AgentThreadWire.MaxTurns - rows.Count).Select(index => Row($"queued-{index}", AgentTurnState.Queued)));
            var project = Basis() with { AgentThread = new("th-test", AgentMode.Propose, rows) };
            var next = Row(testCase["append"]!.GetValue<string>(), AgentTurnState.Queued);
            if (testCase["refused"]?.GetValue<bool>() == true)
            {
                var error = Assert.Throws<AgentTurnException>(() => AgentTurns.Record(next, project, "th-test"));
                Assert.True(error.Error == AgentTurnError.ThreadFull, name);
                continue;
            }
            var saved = AgentTurns.Record(next, project, "th-test");
            var ids = saved.AgentThread!.Turns.Select(turn => turn.Id).ToHashSet();
            foreach (var id in testCase["evicted"]?.AsArray() ?? []) Assert.False(ids.Contains(id!.GetValue<string>()), $"{name}: {id} should be evicted");
            foreach (var id in testCase["kept"]?.AsArray() ?? []) Assert.True(ids.Contains(id!.GetValue<string>()), $"{name}: {id} should stay");
            Assert.True(bought == saved.AgentThread.Turns.SelectMany(turn => turn.Events).Count(item => item.Kind == AgentEventKind.Bought), $"{name}: purchases kept");
        }
    }

    /// <summary>Replays the shared receipt-room cases (#112): a priced action needs somewhere durable for its receipt.</summary>
    [Fact]
    public void APricedActionNeedsSomewhereDurableForItsReceipt()
    {
        var cases = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/receipt-eviction.json"))!["receiptRoom"]!.AsArray();
        Assert.True(cases.Count >= 3);
        foreach (var testCase in cases)
        {
            AgentTurn Row(string id, AgentTurnState state) => Turn(id, []) with { Request = new($"Tighten {id}", [], null), State = state };
            var turns = Enumerable.Range(0, testCase!["history"]!.GetValue<int>()).Select(index => Row($"kept-{index}", AgentTurnState.Kept))
                .Concat(Enumerable.Range(0, testCase["queued"]!.GetValue<int>()).Select(index => Row($"queued-{index}", AgentTurnState.Queued))).ToArray();
            var project = Basis() with { AgentThread = new("th-test", AgentMode.Propose, turns) };
            Assert.True(AgentTurns.HasReceiptRoom(project) == testCase["expect"]!.GetValue<bool>(), testCase["name"]!.GetValue<string>());
        }
    }

    /// <summary>Replays the shared settle-unsaved vector (#112): no saved row is left running without a live run.</summary>
    [Fact]
    public void ATurnThatEndedWithoutASavedTerminalStateSettles()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/settle-unsaved.json"))!;
        var undoName = vector["boughtUndoName"]!.GetValue<string>();
        var cases = vector["cases"]!.AsArray();
        Assert.True(cases.Count >= 6);
        foreach (var testCase in cases)
        {
            var name = testCase!["name"]!.GetValue<string>();
            var row = testCase["row"]!;
            var state = Enum.Parse<AgentTurnState>(row["state"]!.GetValue<string>(), ignoreCase: true);
            var bought = row["bought"]?.GetValue<bool>() == true;
            var turn = Turn("row", []) with
            {
                Request = new("Tighten clip one", [], null), State = state,
                Events = bought ? [new(AgentEventKind.Bought, undoName, "music", At)] : [],
                Steps = row["step"]?.GetValue<bool>() == true ? [new AgentStep("read_clip", true, "Read clip one", 5)] : [],
            };
            var project = Basis() with { AgentThread = new("th-test", AgentMode.Propose, [turn]) };
            if (row["fillsThread"]?.GetValue<bool>() == true)
            {
                // The thread fills to a few bytes under its limit: a state change fits, the time it ended doesn't.
                for (var pass = 0; pass < 3; pass++)
                {
                    var size = AgentThreadWire.Size(project.AgentThread!);
                    var padding = new string('a', Math.Max(0, AgentThreadWire.MaxBytes - 8 - size));
                    turn = turn with { Steps = [new AgentStep("read_clip", true, (turn.Steps.FirstOrDefault()?.Digest ?? "") + padding, 5)] };
                    project = project with { AgentThread = new("th-test", AgentMode.Propose, [turn]) };
                }
                Assert.True(AgentThreadWire.Size(project.AgentThread!) == AgentThreadWire.MaxBytes - 8, $"{name}: fill");
            }
            // A live run's row is pinned: settling may not strip it to make room.
            var pinned = row["pinned"]?.GetValue<bool>() == true ? new HashSet<string>(StringComparer.Ordinal) { "row" } : null;
            var settled = AgentTurns.SettleUnsaved(project, "row", testCase["stopped"]!.GetValue<bool>(), At, pinned);
            var after = settled.AgentThread!.Turns.FirstOrDefault(item => item.Id == "row");
            Assert.True((after?.Steps.Count ?? 0) == (row["step"]?.GetValue<bool>() == true ? 1 : 0), $"{name}: steps");
            var expected = testCase["expect"]?.GetValue<string>();
            Assert.True(string.Equals(after?.State.ToString(), expected, StringComparison.OrdinalIgnoreCase), $"{name}: {after?.State}");
            if (testCase["completedAt"]?.GetValue<bool>() is { } ended) Assert.True((after?.CompletedAt is not null) == ended, $"{name}: completedAt");
            Assert.True((after?.Events.Count ?? 0) == (bought ? 1 : 0), $"{name}: purchase");
        }
    }

    [Fact]
    public void AThreadThatFitsOnlyByStrippingAPinnedRowRefusesTheSave()
    {
        var before = Basis();
        var after = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, before);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(before, after, "style", "Style", "Style"));
        var digest = string.Concat(Enumerable.Repeat("Checked the pacing of the intro. ", 3_000));
        var resuming = ResumingRow(change) with
        {
            Steps = Enumerable.Range(0, 24).Select(step => new AgentStep("read_clip", true, $"{step} {digest}", 5)).ToArray(),
        };
        var project = after with { AgentThread = new("th-test", AgentMode.Propose, [resuming]) };
        var next = Turn("next", [change]) with { State = AgentTurnState.Kept };

        var error = Assert.Throws<AgentTurnException>(() => AgentTurns.Record(next, project, "th-test", Pinned));
        Assert.Equal(AgentTurnError.ThreadFull, error.Error);
        var unpinned = AgentTurns.Record(next, project, "th-test");
        Assert.Empty(unpinned.AgentThread!.Turns.Single(turn => turn.Id == "resuming").Steps);
    }

    [Fact]
    public void UndoSecondProposalKeepsAnEarlierHandEditInTheSameTurn()
    {
        var basis = Basis();
        var first = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, basis);
        var firstChange = Assert.IsType<AgentChange>(AgentTurns.Change(basis, first, "first", "Style", "Style"));
        var running = AgentTurns.Record(Turn("t1", [firstChange]) with { State = AgentTurnState.Running }, first, "th-test");
        var hand = AgentTurns.LogHandEdit(running, Setting(JsonNode.Parse("""{"captions":{"styleId":"vox-bold"}}""")!, running), "Hand style", "Captions", At);
        var second = Setting(JsonNode.Parse("""{"captions":{"styleId":"vox-highlight"}}""")!, hand);
        var secondChange = Assert.IsType<AgentChange>(AgentTurns.Change(hand, second, "second", "Style again", "Style again"));
        var pending = AgentTurns.Record(hand.AgentThread!.Turns[0] with { Changes = [firstChange, secondChange], State = AgentTurnState.Pending }, second, "th-test");
        var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(pending));

        var plan = AgentTurns.PlanUndo(reopened, "t1", secondChange.Id);
        Assert.False(plan.RequiresConfirmation);
        var undone = AgentTurns.Undo(reopened, plan);
        Assert.Equal(EditingBytes(hand), EditingBytes(undone));
        Assert.Contains(undone.AgentThread!.Turns[0].Events, item => item.Kind == AgentEventKind.Hand && item.UndoName == "Hand style");
    }

    [Fact]
    public void AHandEditGoesOnTheLatestHistoryRowAndSurvivesRemovingAQueuedRequest()
    {
        var basis = Basis();
        var first = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, basis);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(basis, first, "first", "Style", "Style"));
        var project = AgentTurns.Record(Turn("t1", [change]) with { State = AgentTurnState.Running }, first, "th-test");
        project = AgentTurns.Record(Turn("t2", []) with { State = AgentTurnState.Queued, Summary = "" }, project, "th-test");

        var hand = AgentTurns.LogHandEdit(project, Setting(JsonNode.Parse("""{"captions":{"styleId":"vox-bold"}}""")!, project), "Hand style", "Captions", At);
        Assert.Equal(["Hand style"], hand.AgentThread!.Turns.Single(turn => turn.Id == "t1").Events.Select(item => item.UndoName));
        Assert.Empty(hand.AgentThread!.Turns.Single(turn => turn.Id == "t2").Events);

        var removed = AgentTurns.RemoveQueued(hand, "t2");
        Assert.Equal(["t1"], removed.AgentThread!.Turns.Select(turn => turn.Id));
        Assert.Contains(removed.AgentThread!.Turns[0].Events, item => item.Kind == AgentEventKind.Hand && item.UndoName == "Hand style");
    }

    [Fact]
    public void QueuedSnapshotNeverReplacesAStartedTurn()
    {
        var queued = Turn("t1", []) with { State = AgentTurnState.Queued, Summary = "" };
        var saved = AgentTurns.Record(queued, Basis(), "th-test");
        var started = AgentTurns.Record(queued with { State = AgentTurnState.Running }, saved, "th-test");

        Assert.Equal(AgentTurnError.NotPending, Assert.Throws<AgentTurnException>(() => AgentTurns.Record(queued, started, "th-test")).Error);
        Assert.Equal(AgentTurnState.Running, started.AgentThread!.Turns.Single().State);
    }

    [Fact]
    public void RemoveUnstartedDropsOnlyATurnThatDidNothing()
    {
        var basis = Basis();
        var edited = Setting(JsonNode.Parse("""{"captions":{"styleId":"off"}}""")!, basis);
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(basis, edited, "style", "Style", "Style"));
        var empty = Turn("t1", []) with { State = AgentTurnState.Running, Summary = "" };
        var project = AgentTurns.Record(empty, edited, "th-test");
        project = AgentTurns.Record(Turn("t2", [change]) with { State = AgentTurnState.Running }, project, "th-test");

        var removed = AgentTurns.RemoveUnstarted(project, "t1");
        Assert.Equal(["t2"], removed.AgentThread!.Turns.Select(turn => turn.Id));
        Assert.Same(removed, AgentTurns.RemoveUnstarted(removed, "t2"));
    }

    /// <summary>#114 round 7 with #112's parallel turns: a restored snapshot or a loaded file never brings back a live turn. A
    /// running turn is stopped unless a session still runs it, and every turn it runs stays running.</summary>
    [Fact]
    public void ARestoredSnapshotKeepsOnlyTheLiveTurnsRunning()
    {
        var project = Record("t3", [], Record("t2", [], Record("t1", [], Basis())));
        var thread = project.AgentThread!;
        var running = project with { AgentThread = thread with { Turns = [.. thread.Turns.Select(turn => turn with { State = AgentTurnState.Running })] } };
        Assert.Equal([AgentTurnState.Stopped, AgentTurnState.Running, AgentTurnState.Running],
            AgentTurns.RecoveringAfterRelaunch(running, new HashSet<string> { "t2", "t3" }).AgentThread!.Turns.Select(turn => turn.State));
        Assert.All(AgentTurns.RecoveringAfterRelaunch(running).AgentThread!.Turns, turn => Assert.Equal(AgentTurnState.Stopped, turn.State));
    }

    /// <summary>MERGE4: Undo replaces the snapshot's queued rows with the chat's queue. A legacy queued row that held a
    /// receipt and is not in that queue still counts toward spent, on a history row.</summary>
    [Fact]
    public void ReplacingQueuedRowsKeepsADroppedLegacyReceipt()
    {
        var history = Turn("h1", []) with { State = AgentTurnState.Kept, Summary = "Kept." };
        var receipt = new AgentEvent(AgentEventKind.Bought, "$1.25", "music", At);
        var queued = Turn("q-legacy", []) with
        {
            State = AgentTurnState.Queued, Summary = "", Request = new("Keep the beat.", []), Events = [receipt],
        };
        var project = Basis() with { AgentThread = new("th-test", AgentMode.Propose, [history, queued]) };
        var replaced = AgentTurns.ReplacingQueuedRows(project, [], project.AgentThread);
        Assert.Equal(1.25m, AgentOffers.Spent(replaced));
        Assert.DoesNotContain(replaced.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued);
        Assert.Contains(replaced.AgentThread.Turns, turn => turn.State != AgentTurnState.Queued && turn.Events.Contains(receipt));
    }

    private static AgentTurn Turn(string id, IReadOnlyList<AgentChange> changes) => new(id, AgentTurnKind.Agent, At,
        new("Edit this", []), "claude-code", "default", "Changed the edit", [], AgentTurnState.Pending, changes, [], []);

    private static Project Record(string id, IReadOnlyList<AgentChange> changes, Project project) => AgentTurns.Record(Turn(id, changes), project, "th-test");

    private static Project Basis()
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "projects", "clip-from-long-take.voxclip")));
        return ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project with { AgentThread = new("th-test", AgentMode.Propose, []) }));
    }

    private static string EditingBytes(Project project) => ProjectSerialization.Serialize(project with { AgentThread = project.AgentThread! with { Turns = [] } });

    private static Project Setting(JsonNode changes, Project project)
    {
        static void Merge(JsonObject basis, JsonObject changes)
        {
            foreach (var (key, value) in changes)
            {
                if (basis[key] is JsonObject oldObject && value is JsonObject newObject) Merge(oldObject, newObject);
                else basis[key] = value?.DeepClone();
            }
        }
        var document = JsonNode.Parse(ProjectSerialization.Serialize(project))!.AsObject();
        Merge(document, changes.AsObject());
        return ProjectSerialization.Deserialize(document.ToJsonString());
    }

    private static IEnumerable<JsonNode> Cases(string name) => JsonNode.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", name)))!.AsArray().OfType<JsonNode>();
    private static string Text(JsonNode node, string key) => node[key]!.GetValue<string>();
    private static IEnumerable<JsonNode> Items(JsonNode node, string key) => node[key]?.AsArray().OfType<JsonNode>() ?? [];
    private static IEnumerable<string> Strings(JsonNode node, string key) => Items(node, key).Select(item => item.GetValue<string>());
}
