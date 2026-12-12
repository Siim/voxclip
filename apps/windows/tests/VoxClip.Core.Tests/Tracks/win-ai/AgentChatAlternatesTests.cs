using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatAlternatesTests
{
    [Fact]
    public async Task AlternatesValidationVectors()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/alternates-cases.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        foreach (var entry in fixture["cases"]!.AsArray())
        {
            var name = entry!["name"]!.GetValue<string>();
            var valid = entry["valid"]!.GetValue<bool>();
            var args = JsonElement.Parse(entry["args"]!.ToJsonString());
            if (valid)
            {
                var result = await HarnessTools.Call(HarnessTool.ProposeTimeline, args, project, FixtureLoader.SharedRoot, ct: TestContext.Current.CancellationToken);
                Assert.False(result.Fields.ContainsKey("refusals"), $"Expected valid case '{name}' to succeed");
                var expectedCount = entry["count"]!.GetValue<int>();
                var expectedLabels = entry["labels"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray();
                var reply = new JsonObject
                {
                    ["say"] = name,
                    ["calls"] = new JsonArray(new JsonObject { ["tool"] = "propose_timeline", ["args"] = entry["args"]!.DeepClone() }),
                    ["done"] = true,
                };
                var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector([reply]), "fixture");
                await session.SendAsync(new AgentRequest(name, []), TestContext.Current.CancellationToken);
                var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
                var change = Assert.Single(saved.AgentThread!.Turns[^1].Changes);
                Assert.NotNull(change.Alternates);
                Assert.Equal(expectedCount, change.Alternates!.Count);
                Assert.Equal(expectedLabels, change.Alternates.Select(alt => alt.Label).ToArray());
                Assert.Equal("A", change.ChosenAlternate);
            }
            else
            {
                string? refusal = null;
                try { _ = await HarnessTools.Call(HarnessTool.ProposeTimeline, args, project, FixtureLoader.SharedRoot, ct: TestContext.Current.CancellationToken); }
                catch (HarnessException exception) { refusal = exception.Message; }
                Assert.True(refusal is not null, $"Expected invalid case '{name}' to be refused");
                if (entry["refusal"]?.GetValue<string>() is { } expected) Assert.Equal(expected, refusal);
            }
        }
    }

    [Fact]
    public async Task ProposeHookVersionsPreviewKeepBAsOneStepAndUndoWithBApplied()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["proposeHooks"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        Assert.Equal(10, saved.SchemaVersion);
        var turn = Assert.Single(saved.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.Equal(AgentReviewState.NeedsYou, turn.ReviewState(change));
        Assert.Equal("A", change.ChosenAlternate);
        Assert.Equal(section["expectedLabels"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray(),
            change.Alternates!.Select(alt => alt.Label).ToArray());
        // Version A applied at dispatch.
        Assert.Equal("w1", saved.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Equal("w6", saved.Edits.Clips[0].Parts![0].EndWordId);

        // Preview B does not mutate the saved project.
        var previewB = AgentTurns.PreviewAlternate(saved, turn.Id, change.Id, "B");
        Assert.Equal(section["hookBStartWordId"]!.GetValue<string>(), previewB.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Equal(section["hookBEndWordId"]!.GetValue<string>(), previewB.Edits.Clips[0].Parts![0].EndWordId);
        Assert.Equal("w1", saved.Edits.Clips[0].Parts![0].StartWordId);

        // Keep B applies B, keeps it, and withdraws A in one step.
        var keptB = AgentTurns.ChooseAlternate(saved, turn.Id, change.Id, "B");
        var reopenedKeptB = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(keptB));
        Assert.Equal(section["hookBStartWordId"]!.GetValue<string>(), reopenedKeptB.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Equal(section["hookBEndWordId"]!.GetValue<string>(), reopenedKeptB.Edits.Clips[0].Parts![0].EndWordId);
        var keptRow = Assert.Single(reopenedKeptB.AgentThread!.Turns[0].Changes);
        Assert.Equal(AgentReviewState.Kept, reopenedKeptB.AgentThread.Turns[0].ReviewState(keptRow));
        Assert.Null(keptRow.Alternates);
        Assert.Null(keptRow.ChosenAlternate);

        // Undo with B applied removes the change and restores the original opening.
        var undoPlan = AgentTurns.PlanUndo(reopenedKeptB, turn.Id, keptRow.Id);
        Assert.False(undoPlan.RequiresConfirmation);
        var undone = AgentTurns.Undo(reopenedKeptB, undoPlan);
        Assert.Equal(section["originalStartWordId"]!.GetValue<string>(), undone.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Equal(section["originalEndWordId"]!.GetValue<string>(), undone.Edits.Clips[0].Parts![0].EndWordId);
        Assert.Equal(AgentChangeState.Undone, undone.AgentThread!.Turns[0].Changes[0].State);
    }

    [Fact]
    public async Task ClaudeModePicksFirstCleanAndOffersOthersUnderDone()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["claudePicksFirst"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture", defaultMode: AgentMode.Claude);
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var turn = Assert.Single(saved.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.Equal(AgentTurnState.Kept, turn.State);
        Assert.Equal(AgentReviewState.Kept, turn.ReviewState(change));
        Assert.Equal(section["chosen"]!.GetValue<string>(), change.ChosenAlternate);
        Assert.Equal(section["otherCount"]!.GetValue<int>(), change.OtherVersionCount);

        // Choosing another version from Done switches in one step and withdraws the others.
        var switched = AgentTurns.ChooseAlternate(saved, turn.Id, change.Id, section["switchTo"]!.GetValue<string>());
        Assert.Equal(section["switchedStartWordId"]!.GetValue<string>(), switched.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Null(switched.AgentThread!.Turns[0].Changes[0].Alternates);
    }

    [Fact]
    public async Task ClaudeModeSkipsVersionFlaggedByCheck()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());

        var musicSection = replay["claudeSkipsFlaggedMusic"]!;
        var musicSession = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(musicSection["replies"]!.AsArray()), "fixture", defaultMode: AgentMode.Claude);
        await musicSession.SendAsync(new AgentRequest(musicSection["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var musicChange = Assert.Single(musicSession.Project.AgentThread!.Turns[0].Changes);
        Assert.Equal(musicSection["chosen"]!.GetValue<string>(), musicChange.ChosenAlternate);
        Assert.Equal("Warm acoustic", MusicProject.Entry("clip-main", musicSession.Project)?.Title);
        Assert.Equal(1, musicChange.OtherVersionCount);

        var hookSection = replay["claudeSkipsCheckedHook"]!;
        var hookSession = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(hookSection["replies"]!.AsArray()), "fixture", defaultMode: AgentMode.Claude);
        await hookSession.SendAsync(new AgentRequest(hookSection["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var hookChange = Assert.Single(hookSession.Project.AgentThread!.Turns[0].Changes);
        Assert.Equal(hookSection["chosen"]!.GetValue<string>(), hookChange.ChosenAlternate);
        Assert.Equal(hookSection["expectedStartWordId"]!.GetValue<string>(), hookSession.Project.Edits.Clips[0].Parts![0].StartWordId);
    }

    [Fact]
    public async Task ReviseReplacesTheWholeAlternateSet()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseReplacesSet"]!;
        var replies = section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var original = Assert.Single(turn.Changes);
        Assert.True(original.HasAlternates);

        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, original.Id)),
            TestContext.Current.CancellationToken);
        var revised = Assert.Single(session.Project.AgentThread!.Turns[0].Changes);
        Assert.Equal(section["expectedStartWordId"]!.GetValue<string>(), session.Project.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Equal(section["expectedVersion"]!.GetValue<int>(), revised.ReviewVersion);
        Assert.Equal(section["expectedPreviousLabel"]!.GetValue<string>(), revised.PreviousLabel);
        Assert.Null(revised.Alternates);
        Assert.Null(revised.ChosenAlternate);
    }

    /// <summary>Paid versions are #129: a revision made only of offers is refused, and the applied cut row stays as it was.</summary>
    [Fact]
    public async Task ARevisionMadeOnlyOfOffersIsRefused()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseIntoPaidVersions"]!;
        var replies = section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var original = Assert.Single(turn.Changes);
        var expectedCuts = section["expectedCutWordIds"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray();
        Assert.Equal(expectedCuts, session.Project.Edits.CutWordIds);

        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, original.Id)),
            TestContext.Current.CancellationToken);
        var after = session.Project.AgentThread!.Turns[0];
        Assert.Equal(JsonSerializer.Serialize(original), JsonSerializer.Serialize(Assert.Single(after.Changes)));
        Assert.Empty(after.Offers);
        Assert.Equal(expectedCuts, session.Project.Edits.CutWordIds);
        Assert.Empty(session.Project.VoiceLab.Segments);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        Assert.Contains(session.Project.AgentThread!.Turns[^1].Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
    }

    /// <summary>S8: a purchase that settles after its offer was declined keeps its receipt and spend, matched by the
    /// offer's ID.</summary>
    [Fact]
    public async Task AReceiptForADeclinedOfferIsKept()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["lateReceiptOnDeclinedOffer"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        // The purchase started from the offered record; the live offer was declined before its receipt arrived.
        var offered = Assert.Single(turn.Offers);
        var turns = session.Project.AgentThread!.Turns.ToArray();
        turns[0] = turn with { Offers = [offered with { State = AgentOfferState.Declined }] };
        var declined = session.Project with { AgentThread = session.Project.AgentThread with { Turns = turns } };
        var receipt = new AgentOffers.Receipt(section["receipt"]!["assetId"]!.GetValue<string>(),
            decimal.Parse(section["receipt"]!["usd"]!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture));
        var settled = AgentOffers.RecordPurchase(declined, offered, receipt, DateTimeOffset.UnixEpoch);
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(settled));
        var offer = saved.AgentThread!.Turns[0].Offers.Single(item => item.Id == offered.Id);
        Assert.Equal(AgentOfferState.Bought, offer.State);
        Assert.Equal(receipt.AssetId, offer.AssetId);
        Assert.Equal(decimal.Parse(section["expectedSpentUSD"]!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture),
            AgentOffers.Spent(saved));
    }

    private static RawCompletion Completion(JsonNode reply, string model) => new(null, reply.DeepClone(), model, new StopKind.Complete(), null, null);

    /// <summary>A script whose reply at <paramref name="gate"/> signals <c>Entered</c>, then waits for <c>Release</c>, so a test
    /// can act while the turn runs.</summary>
    private static (ScriptedConnector.Reply[] Script, TaskCompletionSource Entered, TaskCompletionSource Release) Gated(
        IEnumerable<JsonNode?> replies, int gate)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var script = replies.Select((reply, index) => index != gate
            ? (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model)))
            : async (_, model, token) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(token);
                return Completion(reply!, model);
            }).ToArray();
        return (script, entered, release);
    }

    private static int NoteCount(JsonNode section, AgentTurn? turn) =>
        (turn?.Check?.Lines ?? []).Count(line => line == section["expectedNote"]?.GetValue<string>());

    /// <summary>Runs a Revise of the first turn's first row and calls <paramref name="decide"/> while it waits for its reply.</summary>
    private static async Task<(AgentChatSession Session, AgentTurn Turn, AgentChange Row, Project Decided)> ReviseWhileDeciding(
        JsonNode section, Func<Project, AgentTurn, AgentChange, Project> decide)
    {
        var cancellation = TestContext.Current.CancellationToken;
        var initial = section["initialReplies"]!.AsArray().ToArray();
        var gated = Gated(initial.Concat(section["reviseReplies"]!.AsArray()), initial.Length);
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(gated.Script), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var turn = session.Project.AgentThread!.Turns[0];
        var row = turn.Changes[0];
        var revising = session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, row.Id)),
            cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Project decided;
        try
        {
            decided = decide(session.Project, turn, row);
            session.UpdateProject(decided);
        }
        finally { gated.Release.TrySetResult(); }
        await revising.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        return (session, turn, row, decided);
    }

    /// <summary>The creator's choice wins at a Revise turn's publish (#114 T4). Keeping the aimed row while the revision runs is
    /// never blocked: the revision is refused as stale, the kept row stays, and the Revise turn says why once.</summary>
    [Fact]
    public async Task KeepingTheAimedRowDuringARevisionWins()
    {
        var section = Section("reviseAfterKeep");
        var (session, _, row, kept) = await ReviseWhileDeciding(section, (project, turn, change) =>
        {
            Assert.Equal(2, change.Alternates?.Count);
            return AgentTurns.ChooseAlternate(project, turn.Id, change.Id, section["keep"]!.GetValue<string>());
        });

        var after = Assert.Single(session.Project.AgentThread!.Turns[0].Changes);
        Assert.Equal(JsonSerializer.Serialize(kept.AgentThread!.Turns[0].Changes[0]), JsonSerializer.Serialize(after));
        Assert.Null(after.Alternates);
        Assert.Equal(AgentReviewState.Kept, after.Review);
        Assert.Equal(section["expectedStartWordId"]!.GetValue<string>(), session.Project.Edits.Clips[0].Parts![0].StartWordId);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        var revision = session.Project.AgentThread!.Turns[^1];
        Assert.Contains(revision.Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
        Assert.Equal(1, NoteCount(section, revision));
    }

    /// <summary>Undo during Revise: the row stays undone, the revision is refused, and the Revise turn says why once.</summary>
    [Fact]
    public async Task UndoingTheAimedRowDuringARevisionWins()
    {
        var section = Section("reviseAfterUndo");
        var (session, _, _, undone) = await ReviseWhileDeciding(section, (project, turn, change) =>
            AgentTurns.Undo(project, AgentTurns.PlanUndo(project, turn.Id, change.Id)));

        Assert.Equal(AgentChangeState.Undone, session.Project.AgentThread!.Turns[0].Changes[0].State);
        Assert.Equal(JsonSerializer.Serialize(undone.Edits.Clips), JsonSerializer.Serialize(session.Project.Edits.Clips));
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        var revision = session.Project.AgentThread!.Turns[^1];
        Assert.Contains(revision.Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
        Assert.Equal(1, NoteCount(section, revision));
    }

    /// <summary>Keep All during a turn is never blocked. A Revise of a row it kept is refused; the row stays kept.</summary>
    [Fact]
    public async Task KeepAllDuringARevisionWins()
    {
        var section = Section("keepAllDuringRevise");
        var (session, _, _, _) = await ReviseWhileDeciding(section, (project, _, _) => AgentTurns.KeepAll(project));

        var first = session.Project.AgentThread!.Turns[0];
        Assert.Equal(AgentTurnState.Kept, first.State);
        Assert.Equal(AgentReviewState.Kept, first.ReviewState(first.Changes[0]));
        Assert.Equal(section["expectedMusicTitle"]!.GetValue<string>(), MusicProject.Entry("clip-main", session.Project)?.Title);
        Assert.Equal(1, NoteCount(section, session.Project.AgentThread!.Turns[^1]));
    }

    /// <summary>Undo Both during a turn: the running turn made the dependant. Its next publish writes its other rows, leaves the
    /// undone row as the creator set it, keeps running to the end, and says so once.</summary>
    [Fact]
    public async Task UndoBothDuringATurnLeavesTheRunningTurnsDependantUndone()
    {
        var section = Section("undoBothDuringTurn");
        var cancellation = TestContext.Current.CancellationToken;
        var initial = section["initialReplies"]!.AsArray().ToArray();
        var gated = Gated(initial.Concat(section["laterReplies"]!.AsArray()), initial.Length + 1);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(gated.Script), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var first = session.Project.AgentThread!.Turns[0];
        var hook = first.Changes[0];

        var running = session.SendAsync(new AgentRequest(section["laterRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        AgentTurn later;
        AgentChange dependant;
        try
        {
            later = session.Project.AgentThread!.Turns[^1];
            Assert.Equal(AgentTurnState.Running, later.State);
            dependant = later.Changes[0];
            var plan = AgentTurns.PlanUndo(session.Project, first.Id, hook.Id);
            Assert.True(plan.RequiresConfirmation);
            session.UpdateProject(AgentTurns.Undo(session.Project, plan, confirmed: true));
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(AgentChangeState.Undone, turns[0].Changes[0].State);
        var published = turns[^1];
        Assert.Equal(later.Id, published.Id);
        Assert.Equal(2, published.Changes.Count);
        Assert.Equal(AgentChangeState.Undone, published.Changes.Single(change => change.Id == dependant.Id).State);
        Assert.Equal(section["expectedMusicTitle"]!.GetValue<string>(), MusicProject.Entry("clip-main", session.Project)?.Title);
        Assert.Equal(1, NoteCount(section, published));
    }

    /// <summary>Choosing B while the turn that made the versions still runs is never blocked. The turn's next publish leaves the
    /// chosen row as the creator set it and says so once.</summary>
    [Fact]
    public async Task ChoosingAVersionWhileItsTurnRunsSurvivesTheTurnsNextPublish()
    {
        var section = Section("chooseWhileRunning");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated(section["replies"]!.AsArray(), 1);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(gated.Script), "fixture");
        var running = session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Project chosen;
        try
        {
            var turn = session.Project.AgentThread!.Turns[^1];
            var row = Assert.Single(turn.Changes);
            Assert.Equal(2, row.Alternates?.Count);
            chosen = AgentTurns.ChooseAlternate(session.Project, turn.Id, row.Id, section["choose"]!.GetValue<string>());
            session.UpdateProject(chosen);
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        var published = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(AgentTurnState.Pending, published.State);
        Assert.Equal(JsonSerializer.Serialize(chosen.AgentThread!.Turns[^1].Changes), JsonSerializer.Serialize(published.Changes));
        Assert.Equal(section["hookBStartWordId"]!.GetValue<string>(), session.Project.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Equal(1, NoteCount(section, published));
    }

    /// <summary>Choosing while the turn that made the versions is parked on a question is never blocked. The answer resumes the
    /// turn from the live thread, so its later publish keeps the choice, with no note.</summary>
    [Fact]
    public async Task ChoosingWhileTheTurnIsParkedIsNeverBlocked()
    {
        var section = Section("chooseWhileParked");
        var cancellation = TestContext.Current.CancellationToken;
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector([.. section["replies"]!.AsArray()]), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        var chosen = AgentTurns.ChooseAlternate(session.Project, turn.Id, change.Id, "B");
        session.UpdateProject(chosen);

        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        var after = session.Project.AgentThread!.Turns[0];
        Assert.Equal(JsonSerializer.Serialize(chosen.AgentThread!.Turns[0].Changes[0]), JsonSerializer.Serialize(after.Changes[0]));
        Assert.Equal(section["hookBStartWordId"]!.GetValue<string>(), session.Project.Edits.Clips[0].Parts![0].StartWordId);
        Assert.Equal(0, NoteCount(Section("chooseWhileRunning"), after));
    }

    /// <summary>#114 V1: a failed Revise turn is saved for a retry. A retry after the creator kept the aimed row is refused as
    /// stale, and the kept row stays.</summary>
    [Fact]
    public async Task ARetriedRevisionOfARowKeptAfterItFailedIsRefused()
    {
        var section = Section("reviseAfterKeep");
        var cancellation = TestContext.Current.CancellationToken;
        var revision = section["reviseReplies"]![0]!;
        var script = section["initialReplies"]!.AsArray()
            .Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model))))
            .Append((_, _, _) => Task.FromException<RawCompletion>(new InvalidOperationException("The scripted connector failed.")))
            .Append((_, model, _) => Task.FromResult(Completion(revision, model))).ToArray();
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(script), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var row = Assert.Single(turn.Changes);

        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, row.Id)),
            cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Failed>(session.Status);
        var kept = AgentTurns.ChooseAlternate(session.Project, turn.Id, row.Id, section["keep"]!.GetValue<string>());
        session.UpdateProject(kept);

        await session.ResumeAsync(ct: cancellation);
        var after = session.Project.AgentThread!.Turns[0].Changes[0];
        Assert.Equal(JsonSerializer.Serialize(kept.AgentThread!.Turns[0].Changes[0]), JsonSerializer.Serialize(after));
        Assert.Equal(AgentReviewState.Kept, after.Review);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        var retried = session.Project.AgentThread!.Turns[^1];
        Assert.Contains(retried.Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
        Assert.Equal(1, NoteCount(section, retried));
    }

    /// <summary>#114 V1: Stop on a Revise turn parked on a question ends the turn; its transcript stays.</summary>
    [Fact]
    public async Task StopOnAParkedRevisionEndsTheTurn()
    {
        var section = Section("reviseAfterKeep");
        var cancellation = TestContext.Current.CancellationToken;
        var replies = section["initialReplies"]!.AsArray().Append(section["reviseQuestion"]).ToArray();
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(replies!), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var row = Assert.Single(turn.Changes);
        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, row.Id)),
            cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var parked = session.Project.AgentThread!.Turns[^1];

        session.Stop();
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        var stopped = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(parked.Id, stopped.Id);
        Assert.Equal(parked.Summary, stopped.Summary);
        Assert.Equal(AgentTurnState.Stopped, stopped.State);
    }

    /// <summary>#114 V3: a steer's row is recorded when the steer is accepted. Keeping that row before the steer goes out makes
    /// the steered revision stale: it is refused, the kept row stays, and the turn says why once.</summary>
    [Fact]
    public async Task ARowKeptBetweenSteerAcceptanceAndConsumptionIsNotRevised()
    {
        var section = Section("steerAfterKeep");
        var cancellation = TestContext.Current.CancellationToken;
        var initial = section["initialReplies"]!.AsArray().Concat(section["musicReplies"]!.AsArray()).ToArray();
        var gated = Gated(initial.Concat(section["reviseReplies"]!.AsArray()), initial.Length);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(gated.Script), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await session.SendAsync(new AgentRequest(section["musicRequest"]!.GetValue<string>(), []), cancellation);
        var turns = session.Project.AgentThread!.Turns;
        var hook = turns[0].Changes[0];
        var musicTurn = turns[^1];
        var music = musicTurn.Changes[0];

        var revising = session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turns[0].Id, hook.Id)),
            cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Project kept;
        try
        {
            await session.SteerAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(musicTurn.Id, music.Id)),
                cancellation);
            kept = AgentTurns.KeepChange(session.Project, musicTurn.Id, music.Id);
            session.UpdateProject(kept);
        }
        finally { gated.Release.TrySetResult(); }
        await revising.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        var after = session.Project.AgentThread!.Turns.Single(turn => turn.Id == musicTurn.Id).Changes[0];
        Assert.Equal(JsonSerializer.Serialize(kept.AgentThread!.Turns.Single(turn => turn.Id == musicTurn.Id).Changes[0]), JsonSerializer.Serialize(after));
        Assert.Equal(AgentReviewState.Kept, after.Review);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        var revision = session.Project.AgentThread!.Turns[^1];
        Assert.Contains(revision.Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
        Assert.Equal(1, NoteCount(section, revision));
    }

    /// <summary>X1: an answer accepted for a parked turn whose preflight then fails never goes out. It is dropped and quoted once,
    /// and a later, unrelated send isn't aimed by it.</summary>
    [Fact]
    public async Task AnAnswerWhosePreflightFailedIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var replies = section["initialReplies"]!.AsArray().Concat(section["musicReplies"]!.AsArray()).Append(section["reviseQuestion"])
            .Concat(section["nextReplies"]!.AsArray()).ToArray();
        var connector = new ScriptedConnector(replies!);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new List<string>();
        session.NotSent = notices.Add;
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await session.SendAsync(new AgentRequest(section["musicRequest"]!.GetValue<string>(), []), cancellation);
        var turns = session.Project.AgentThread!.Turns;
        var hook = turns[0].Changes[0];
        var music = turns[1].Changes[0];
        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turns[0].Id, hook.Id)),
            cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);

        connector.Status = new ConnectorStatus.Unavailable("The connector is offline.");
        await session.SendAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turns[1].Id, music.Id)),
            cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(session.Status);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);

        connector.Status = new ConnectorStatus.Ready();
        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        var last = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(next, last.Request.Text);
        Assert.Equal(AgentAimKind.Clip, last.Request.Aim?.Kind);
        Assert.Single(notices);
    }

    /// <summary>X1: a steer accepted while a turn runs is dropped and quoted once when the turn is stopped before it went out.</summary>
    [Fact]
    public async Task ASteerForAStoppedTurnIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated(section["initialReplies"]!.AsArray().Concat(section["nextReplies"]!.AsArray()), 0);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(gated.Script), "fixture");
        var notices = new List<string>();
        session.NotSent = notices.Add;
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), []), cancellation);
            session.Stop();
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        Assert.Equal(next, session.Project.AgentThread!.Turns[^1].Request.Text);
        Assert.Single(notices);
    }

    private static JsonNode Section(string name) =>
        JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))![name]!;

    private static Project Basis() =>
        ProjectSerialization.Deserialize(JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!["project"]!.ToJsonString());

    [Fact]
    public async Task ClaudeModeRevisionKeepsOnlyTheRevisedRow()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["claudeReviseKeepsOneRow"]!;
        var replies = section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal(2, turn.Changes.Count);
        var flagged = Assert.Single(turn.Changes, change => change.Check is not null);
        var opening = Assert.Single(turn.Changes, change => change.Check is null);
        Assert.Equal(AgentReviewState.NeedsYou, turn.ReviewState(flagged));

        session.UpdateProject(session.Project with { AgentThread = session.Project.AgentThread! with { Mode = AgentMode.Claude } });
        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, opening.Id)),
            TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var after = saved.AgentThread!.Turns[0];
        var revised = Assert.Single(after.Changes, change => change.Id == opening.Id);
        var other = Assert.Single(after.Changes, change => change.Id == flagged.Id);
        // Only the revised row is kept; its other versions stay on the Done row, and the flagged row still needs the creator.
        Assert.Equal(AgentReviewState.Kept, after.ReviewState(revised));
        Assert.Equal(section["expectedVersions"]!.GetValue<int>(), revised.Alternates?.Count);
        Assert.Equal(AgentReviewState.NeedsYou, after.ReviewState(other));
        Assert.NotEqual(true, after.WasKept);
    }

    /// <summary>A card Keep on a change with versions is the creator's decision: it stamps <c>decidedAt</c> whichever version is
    /// kept. Claude mode's own keep of a revised version set records none (#113, #114).</summary>
    [Fact]
    public async Task CardKeepOfAVersionStampsDecidedAtButClaudeModeVersionKeepsDoNot()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var hooks = replay["proposeHooks"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(hooks["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(hooks["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.True(change.HasAlternates);
        Assert.Null(change.DecidedAt);
        var at = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
        var keptChosen = AgentTurns.KeepChange(session.Project, turn.Id, change.Id, at);
        Assert.Equal(at, keptChosen.AgentThread!.Turns[0].Changes[0].DecidedAt);
        var keptB = AgentTurns.ChooseAlternate(session.Project, turn.Id, change.Id, "B");
        Assert.NotNull(keptB.AgentThread!.Turns[0].Changes[0].DecidedAt);

        var section = replay["claudeReviseKeepsOneRow"]!;
        var replies = section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
        var claudeSession = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await claudeSession.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var first = Assert.Single(claudeSession.Project.AgentThread!.Turns);
        var opening = Assert.Single(first.Changes, item => item.Check is null);
        claudeSession.UpdateProject(claudeSession.Project with { AgentThread = claudeSession.Project.AgentThread! with { Mode = AgentMode.Claude } });
        await claudeSession.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(first.Id, opening.Id)),
            TestContext.Current.CancellationToken);
        var revised = Assert.Single(claudeSession.Project.AgentThread!.Turns[0].Changes, item => item.Id == opening.Id);
        Assert.Equal(AgentReviewState.Kept, revised.Review);
        Assert.True(revised.HasAlternates);
        Assert.Null(revised.DecidedAt);
    }

    [Fact]
    public async Task ReviseRefusesASetWhoseOtherVersionLeavesTheChange()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseVersionsStayOnChange"]!;
        var replies = section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var original = Assert.Single(turn.Changes);
        var expectedCuts = section["expectedCutWordIds"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray();
        Assert.Equal(expectedCuts, session.Project.Edits.CutWordIds);

        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, original.Id)),
            TestContext.Current.CancellationToken);
        // B cuts words outside the original change, so the whole set is refused with the aim rule's text.
        var kept = session.Project.AgentThread!.Turns[0].Changes[0];
        Assert.Null(kept.Alternates);
        Assert.Equal(original.ReviewVersion, kept.ReviewVersion);
        Assert.Equal(expectedCuts, session.Project.Edits.CutWordIds);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        Assert.Contains(session.Project.AgentThread!.Turns[^1].Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
    }

    /// <summary>Parity (#114): a bed that must be made is one priced change, quoted on the story clip's rendered parts on
    /// both Cores.</summary>
    [Fact]
    public async Task AMusicBedQuoteUsesTheClipsRenderedParts()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["musicBedQuote"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var offer = Assert.Single(Assert.Single(session.Project.AgentThread!.Turns).Offers);
        Assert.Equal(AgentOfferKind.GenerateMusic, offer.Kind);
        Assert.Equal(section["expectedQuoteUSD"]!.GetValue<string>(), offer.QuoteUSD);
    }

    /// <summary>#114 V2: the readers refuse a stored version with nothing in it; preview and choose refuse one too, changing
    /// nothing.</summary>
    [Fact]
    public void AnEmptyVersionIsNeitherPreviewedNorChosen()
    {
        var golden = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/agent-chat/v10-project.voxclip"));
        var thread = golden.AgentThread!;
        var turn = thread.Turns[0];
        var change = turn.Changes[0];
        Assert.Equal("A", change.ChosenAlternate);
        var empty = change with { Alternates = [change.Alternates![0], change.Alternates[1] with { Patch = [] }] };
        var project = golden with { AgentThread = thread with { Turns = [turn with { Changes = [empty, .. turn.Changes.Skip(1)] }] } };
        Assert.Equal(AgentTurnError.UnknownChange,
            Assert.Throws<AgentTurnException>(() => AgentTurns.PreviewAlternate(project, turn.Id, change.Id, "B")).Error);
        Assert.Equal(AgentTurnError.UnknownChange,
            Assert.Throws<AgentTurnException>(() => AgentTurns.ChooseAlternate(project, turn.Id, change.Id, "B")).Error);
    }
}
