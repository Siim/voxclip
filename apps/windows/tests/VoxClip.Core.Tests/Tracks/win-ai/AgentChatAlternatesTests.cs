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

    /// <summary>The refusal line a turn shows when its revision was refused (#114 T4).</summary>
    private static int RefusalLineCount(string refusal, AgentTurn? turn) =>
        (turn?.Check?.Lines ?? []).Count(line => line == $"Couldn't make this change: {refusal}");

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

    /// <summary>#114 T4: a Revise turn's aimed row kept while it ran (the apps block Keep then, so only a race gets here) makes
    /// the revision stale. It is refused, the kept row stays, and the Revise turn says why once.</summary>
    [Fact]
    public async Task ARevisionOfARowKeptWhileItRanIsRefusedAsStale()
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
        Assert.Equal(1, RefusalLineCount(refusal, revision));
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
        Assert.Equal(1, RefusalLineCount(refusal, retried));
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
        Assert.Equal(1, RefusalLineCount(refusal, revision));
    }

    /// <summary>X1, Z8: an answer accepted for a parked turn whose preflight then fails never goes out. It is dropped and quoted
    /// once, the question reopens on the same turn, and the next answer resumes that turn without the dropped answer's aim.</summary>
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
        session.Notice = notices.Add;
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
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);

        connector.Status = new ConnectorStatus.Ready();
        var revise = session.Project.AgentThread!.Turns[^1];
        await session.SendAsync(new AgentRequest(section["nextRequest"]!.GetValue<string>(), []), cancellation);
        var last = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(revise.Id, last.Id);
        Assert.Equal(AgentAim.Change(turns[0].Id, hook.Id), last.Request.Aim);
        Assert.Equal(music, session.Project.AgentThread!.Turns.Single(turn => turn.Id == turns[1].Id).Changes[0]);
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
        session.Notice = notices.Add;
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

    /// <summary>Y4: a connector that reports its own cancellation, with no Stop and no cancelled token, ends the turn as stopped.
    /// A steer waiting for it is dropped and quoted once; it never becomes a request of its own.</summary>
    [Fact]
    public async Task ASteerWaitingWhenTheConnectorCancelsIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var script = new ScriptedConnector.Reply[]
        {
            async (_, _, token) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(token);
                throw new LlmException(new(LlmErrorKind.Cancelled, VoxClipErrorCode.Cancelled, "The request was cancelled."));
            },
        }.Concat(section["nextReplies"]!.AsArray().Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model)))))
            .ToArray();
        var connector = new ScriptedConnector(script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        var steer = section["steerRequest"]!.GetValue<string>();
        try { await session.SteerAsync(new AgentRequest(steer, []), cancellation); }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Single(connector.Requests);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(next, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(steer, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Single(notices);
    }

    /// <summary>A connector whose status check number <paramref name="call"/> signals <c>Entered</c>, then waits for
    /// <c>Release</c> and says ready. With <paramref name="honorsToken"/>, a cancelled caller token ends the wait by throwing.</summary>
    private static (ScriptedConnector Connector, TaskCompletionSource Entered, TaskCompletionSource Release) HeldCheck(
        ScriptedConnector.Reply[] script, int call, bool honorsToken = true)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(script)
        {
            StatusProbe = async (index, token) =>
            {
                if (index == call)
                {
                    entered.SetResult();
                    if (honorsToken) await release.Task.WaitAsync(token);
                    else await release.Task;
                }
                return new ConnectorStatus.Ready();
            },
        };
        return (connector, entered, release);
    }

    /// <summary>Y5: a steer counts as sent only when its request goes out. Stopped while the between-step check waits, and that
    /// check then says ready, the steer is dropped and quoted once, and no request carries it.</summary>
    [Fact]
    public async Task ASteerStoppedDuringTheBetweenStepCheckIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var looking = Section("steerAfterKeep")["reviseReplies"]!.AsArray()[0];
        var gated = Gated(new[] { looking }.Concat(section["nextReplies"]!.AsArray()), 0);
        var held = HeldCheck(gated.Script, call: 2);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), []), cancellation);
            gated.Release.TrySetResult();
            await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            session.Stop();
        }
        finally
        {
            gated.Release.TrySetResult();
            held.Release.TrySetResult();
        }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Single(held.Connector.Requests);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);
    }

    /// <summary>A turn whose request asks a question while a steer waits for it: the steer stays behind the question, unsent.</summary>
    private static async Task<(AgentChatSession Session, List<string> Notices)> QuestionWithASteerBehindIt(
        JsonNode section, ScriptedConnector connector, TaskCompletionSource entered, TaskCompletionSource release)
    {
        var cancellation = TestContext.Current.CancellationToken;
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { await session.SteerAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), []), cancellation); }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        Assert.Single(connector.Requests);
        return (session, notices);
    }

    private static ScriptedConnector.Reply[] QuestionScript(JsonNode section, out TaskCompletionSource entered, out TaskCompletionSource release)
    {
        var gated = Gated(new[] { section["reviseQuestion"] }.Concat(section["nextReplies"]!.AsArray()), 0);
        entered = gated.Entered;
        release = gated.Release;
        return gated.Script;
    }

    /// <summary>Y11, Z8: when the answer's Resume can't start, the steer that waited behind the question and the answer are both
    /// dropped and quoted once, in order. The question reopens on the same turn, so answering again resumes it and no turn is
    /// left running.</summary>
    [Fact]
    public async Task ASteerBehindAQuestionIsDroppedWhenResumeFails()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector(QuestionScript(section, out var entered, out var release));
        var (session, notices) = await QuestionWithASteerBehindIt(section, connector, entered, release);
        var steer = section["steerRequest"]!.GetValue<string>();
        var answer = section["reviseQuestion"]!["question"]!["answers"]![0]!.GetValue<string>();

        var parked = session.Project.AgentThread!.Turns[^1];
        connector.Status = new ConnectorStatus.Unavailable("The connector is offline.");
        await session.SendAsync(new AgentRequest(answer, []), cancellation);
        var reopened = Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        Assert.Equal(section["reviseQuestion"]!["question"]!["text"]!.GetValue<string>(), reopened.Question.Text);
        Assert.Equal([AgentChatSession.NotSentNotice([steer, answer])], notices);

        connector.Status = new ConnectorStatus.Ready();
        await session.SendAsync(new AgentRequest(answer, []), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(answer, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(steer, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal([parked.Id], session.Project.AgentThread!.Turns.Select(turn => turn.Id));
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Running);
        Assert.Single(notices);
    }

    /// <summary>Y11: a new turn started while one is parked on a question ends the parked turn. The steer that waited behind the
    /// question is dropped and quoted once and never opens the new turn.</summary>
    [Fact]
    public async Task ASteerBehindAQuestionIsDroppedWhenANewTurnStarts()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector(QuestionScript(section, out var entered, out var release));
        var (session, notices) = await QuestionWithASteerBehindIt(section, connector, entered, release);
        var steer = section["steerRequest"]!.GetValue<string>();
        var parked = session.Project.AgentThread!.Turns[^1];

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation, startsNewTurn: true);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(next, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(steer, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Single(turn => turn.Id == parked.Id).State);
        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);
    }

    /// <summary>Y4: the caller's token cancelled while the answer's Resume checks the connector ends the parked turn. The answer
    /// is dropped and quoted once, nothing escapes, and the next send goes out alone.</summary>
    [Fact]
    public async Task AnAnswerWhoseResumeCheckIsCancelledIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var question = Gated(new[] { section["reviseQuestion"] }.Concat(section["nextReplies"]!.AsArray()), -1);
        var held = HeldCheck(question.Script, call: 2);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var parked = session.Project.AgentThread!.Turns[^1];
        var answer = section["reviseQuestion"]!["question"]!["answers"]![0]!.GetValue<string>();

        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var answering = session.SendAsync(new AgentRequest(answer, []), caller.Token);
        await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        caller.Cancel();
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Single(turn => turn.Id == parked.Id).State);
        Assert.Equal([AgentChatSession.NotSentNotice([answer])], notices);

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        Assert.Equal(2, held.Connector.Requests.Count);
        Assert.Equal(next, session.Project.AgentThread!.Turns[^1].Request.Text);
        Assert.Single(notices);
    }

    /// <summary>Y4: the caller's token cancelled while a send's first check waits, which then says ready, starts nothing. A
    /// steer accepted meanwhile is dropped and quoted once, and the next send goes out alone.</summary>
    [Fact]
    public async Task ASteerAcceptedWhileACancelledSendIsCheckedIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var replies = section["nextReplies"]!.AsArray().Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model))));
        var held = HeldCheck(replies.ToArray(), call: 1, honorsToken: false);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        var request = section["initialRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();

        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var sending = session.SendAsync(new AgentRequest(request, []), caller.Token);
        await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, []), cancellation);
            caller.Cancel();
        }
        finally { held.Release.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Empty(held.Connector.Requests);
        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        var sent = Assert.Single(held.Connector.Requests);
        Assert.DoesNotContain(steer, sent.Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(request, sent.Instruction, StringComparison.Ordinal);
        Assert.Equal(next, session.Project.AgentThread!.Turns[^1].Request.Text);
        Assert.Single(notices);
    }

    /// <summary>Each gated reply signals its own <c>Entered</c>, then waits for its own <c>Release</c>.</summary>
    private static (ScriptedConnector.Reply[] Script, TaskCompletionSource[] Entered, TaskCompletionSource[] Release) GatedAt(
        IEnumerable<JsonNode?> replies, params int[] gates)
    {
        var entered = gates.Select(_ => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)).ToArray();
        var release = gates.Select(_ => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)).ToArray();
        var script = replies.Select((reply, index) =>
        {
            var gate = Array.IndexOf(gates, index);
            return gate < 0
                ? (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model)))
                : async (_, model, token) =>
                {
                    entered[gate].SetResult();
                    await release[gate].Task.WaitAsync(token);
                    return Completion(reply!, model);
                };
        }).ToArray();
        return (script, entered, release);
    }

    /// <summary>A turn parked on <c>answerAfterChange</c>'s question, with its steer waiting behind it when
    /// <paramref name="steer"/> is set. The first reply is the first gate.</summary>
    private static async Task<(AgentChatSession Session, List<string> Notices)> PausedQuestion(
        JsonNode section, ScriptedConnector connector, TaskCompletionSource entered, TaskCompletionSource release, bool steer = false,
        Func<Project, Project>? prepare = null)
    {
        var cancellation = TestContext.Current.CancellationToken;
        var session = new AgentChatSession(prepare is null ? Basis() : prepare(Basis()), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        var running = session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { if (steer) await session.SteerAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), []), cancellation); }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        return (session, notices);
    }

    private static (ScriptedConnector Connector, TaskCompletionSource Entered, TaskCompletionSource Release) PausedScript(JsonNode section)
    {
        var gated = Gated(new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()), 0);
        return (new ScriptedConnector(gated.Script), gated.Entered, gated.Release);
    }

    /// <summary>#114 round 6: a paused question blocks nothing, so its answer checks once that the project still matches what
    /// the turn parked over. Unchanged, the same turn resumes with the answer.</summary>
    [Fact]
    public async Task AnAnswerResumesThePausedTurnWhenNothingChanged()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release);
        var parked = session.Project.AgentThread!.Turns[^1];

        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain(section["restartMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal([parked.Id], session.Project.AgentThread!.Turns.Select(turn => turn.Id));
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Empty(notices);
    }

    /// <summary>#114 round 6: an answer given after the project changed closes the paused turn (its transcript stays, marked
    /// stopped), drops and quotes the steer that waited behind it, and starts a new request from the answer that carries the
    /// question.</summary>
    [Fact]
    public async Task AnAnswerAfterAChangeStartsAgainFromIt()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release, steer: true);
        var parked = session.Project.AgentThread!.Turns[^1];
        var project = session.Project;
        session.UpdateProject(project with { Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, section["cutWordId"]!.GetValue<string>()] } });

        var answer = section["answer"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(answer, []), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(section["restartMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(section["steerRequest"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(2, turns.Count);
        Assert.Equal(AgentTurnState.Stopped, turns.Single(turn => turn.Id == parked.Id).State);
        Assert.NotEqual(parked.Id, turns[^1].Id);
        Assert.Equal(answer, turns[^1].Request.Text);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);
    }

    /// <summary>The paused project with one more clip that a Find Clips run recorded as its own turn after the question
    /// (#114 Z13).</summary>
    private static Project WithAFindClipsRun(Project project)
    {
        var clip = project.Edits.Clips[0] with { Id = "clip-found" };
        var next = AgentClipReference.RecordProposal(project with { Edits = project.Edits with { Clips = [.. project.Edits.Clips, clip] } },
            project, "Find Clips", AgentMode.Propose);
        Assert.Equal(AgentTurnKind.Run, next.AgentThread!.Turns[^1].Kind);
        return next;
    }

    /// <summary>Z13: the paused turn is found by its ID, so a Find Clips run appended after it leaves the question stoppable.</summary>
    [Fact]
    public async Task StopReachesAPausedTurnThatAFindClipsRunFollowed()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, _) = await PausedQuestion(section, connector, entered, release);
        var parked = session.Project.AgentThread!.Turns[^1];
        session.UpdateProject(WithAFindClipsRun(session.Project));

        session.Stop();
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Single(turn => turn.Id == parked.Id).State);
        Assert.Equal(AgentTurnKind.Run, session.Project.AgentThread!.Turns[^1].Kind);
    }

    /// <summary>Z13: an answer after a Find Clips run starts again from the answer; the paused turn stops even though it isn't
    /// last.</summary>
    [Fact]
    public async Task AnAnswerAfterAFindClipsRunStartsAgain()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release);
        var parked = session.Project.AgentThread!.Turns[^1];
        session.UpdateProject(WithAFindClipsRun(session.Project));

        var answer = section["answer"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(answer, []), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal([AgentTurnKind.Agent, AgentTurnKind.Run, AgentTurnKind.Agent], turns.Select(turn => turn.Kind));
        Assert.Equal(AgentTurnState.Stopped, turns.Single(turn => turn.Id == parked.Id).State);
        Assert.Equal(answer, turns[^1].Request.Text);
        Assert.Equal([section["restartNotice"]!.GetValue<string>()], notices);
    }

    /// <summary>A picture mark on the replay project's first clip, at its first word.</summary>
    private static AgentAim MarkOnFirstClip(Project project)
    {
        var clip = project.Edits.Clips[0];
        var word = ProjectClock.Build(project).Words.First(word => word.Id == clip.StartWordId);
        return new AgentAim(AgentAimKind.Mark, ClipId: clip.Id, Seconds: 0, RecordingKey: project.Media.Source.FootageKey,
            Shape: new FrameMark(FrameMarkKind.Box, X: 0.25, Y: 0.25, W: 0.5, H: 0.5), SourceSeconds: word.Start + 0.05);
    }

    /// <summary>#114 R10: the answer checks the project at its handoff, in the same step as the send. An edit made while its
    /// marked picture is prepared starts it again, and the steer that waited behind the question never leaves.</summary>
    [Fact]
    public async Task AnEditWhileTheAnswersPictureIsPreparedStartsItAgain()
    {
        var section = Section("answerAfterChange");
        var gated = Gated(new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()), 0);
        var connector = new ScriptedConnector(gated.Script) { SupportsImages = true };
        var (session, notices) = await PausedQuestion(section, connector, gated.Entered, gated.Release, steer: true);
        var parked = session.Project.AgentThread!.Turns[^1];
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        session.MarkedFrame = async (_, _) =>
        {
            framing.TrySetResult();
            await framed.Task;
            return new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        };
        var answer = section["answer"]!.GetValue<string>();
        var answering = session.SendAsync(new AgentRequest(answer, [], MarkOnFirstClip(session.Project)), TestContext.Current.CancellationToken);
        try
        {
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            var project = session.Project;
            session.UpdateProject(project with { Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, section["cutWordId"]!.GetValue<string>()] } });
        }
        finally { framed.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);

        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(section["restartMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(section["steerRequest"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(AgentTurnState.Stopped, turns.Single(turn => turn.Id == parked.Id).State);
        Assert.Equal(answer, turns[^1].Request.Text);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);
    }

    /// <summary>#114 R4: a post caption is part of the project, so editing only it starts the answer again and the steer that
    /// waited behind the question never leaves.</summary>
    [Fact]
    public async Task APostCaptionEditStartsTheAnswerAgain()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release, steer: true);
        var project = session.Project;
        session.UpdateProject(project with { Share = new(new Dictionary<string, string>(project.Share.Captions) { ["full"] = "A post caption the creator wrote." }) });

        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(section["restartMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, sent => sent.Instruction.Contains(section["steerRequest"]!.GetValue<string>(), StringComparison.Ordinal));
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);
    }

    /// <summary>#114 R13: the same cuts in another order, and the same corrections added in another order, are the same
    /// project, so the answer resumes its turn.</summary>
    [Fact]
    public async Task TheSameCutsInAnotherOrderResumeTheAnswer()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release, prepare: project => project with
        {
            Edits = project.Edits with { CutWordIds = ["w2", "w3"], Corrections = new Dictionary<string, string> { ["w2"] = "Two", ["w3"] = "Three" } },
        });
        var parked = session.Project.AgentThread!.Turns[^1];
        var reordered = session.Project;
        session.UpdateProject(reordered with
        {
            Edits = reordered.Edits with { CutWordIds = ["w3", "w2"], Corrections = new Dictionary<string, string> { ["w3"] = "Three", ["w2"] = "Two" } },
        });

        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain(section["restartMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal([parked.Id], session.Project.AgentThread!.Turns.Select(turn => turn.Id));
        Assert.Empty(notices);
    }

    /// <summary>#114 R2: an answer goes only to the question it was given for, and only once. A second click while the first
    /// is out does nothing, and a card left from another question does nothing either.</summary>
    [Fact]
    public async Task ASecondAnswerToTheSameQuestionIsIgnored()
    {
        var section = Section("answerAfterChange");
        var gated = GatedAt(new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()), 0, 1);
        var connector = new ScriptedConnector(gated.Script);
        var (session, _) = await PausedQuestion(section, connector, gated.Entered[0], gated.Release[0]);
        var parked = session.PausedTurnId!;
        var first = session.AnswerAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), parked, TestContext.Current.CancellationToken);
        try
        {
            await gated.Entered[1].Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            await session.AnswerAsync(new AgentRequest("Result", []), parked, TestContext.Current.CancellationToken);
        }
        finally { gated.Release[1].TrySetResult(); }
        await first.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        await session.AnswerAsync(new AgentRequest("Result", []), parked, TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
    }

    /// <summary>#114 R12: a failed status check between the answer's steps drops the steer that waited behind the question and
    /// quotes it, so a later resume never sends it as a request of its own.</summary>
    [Fact]
    public async Task AFailedCheckBetweenAnswerStepsDropsTheWaitingSteer()
    {
        var section = Section("answerAfterChange");
        JsonNode more = new JsonObject { ["say"] = "Looking at the opening.", ["calls"] = new JsonArray(), ["done"] = false };
        JsonNode done = new JsonObject { ["say"] = "Opening on the takeaway.", ["calls"] = new JsonArray(), ["done"] = true };
        var gated = Gated([section["question"], more, done], 0);
        var connector = new ScriptedConnector(gated.Script)
        {
            StatusProbe = (call, _) => Task.FromResult<ConnectorStatus>(call == 3 ? new ConnectorStatus.Unavailable("Signed out for a moment.") : new ConnectorStatus.Ready()),
        };
        var (session, notices) = await PausedQuestion(section, connector, gated.Entered, gated.Release, steer: true);
        var steer = section["steerRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(session.Status);
        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);

        await session.ResumeAsync(ct: TestContext.Current.CancellationToken);
        Assert.DoesNotContain(connector.Requests, sent => sent.Instruction.Contains(steer, StringComparison.Ordinal));
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.Request.Text == steer);
    }

    /// <summary>#114 R6: the billing changed to an API key while the question waited. The question stays open behind the
    /// approval, with its answer neither sent nor quoted; after Allow it opens again, and answering again checks the project.</summary>
    [Fact]
    public async Task ABillingChangeKeepsTheQuestionOpenBehindTheApproval()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release, steer: true);
        var parked = session.PausedTurnId!;
        connector.AuthMethod = "api_key";
        var project = session.Project;
        session.UpdateProject(project with { Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, section["cutWordId"]!.GetValue<string>()] } });

        var answer = section["answer"]!.GetValue<string>();
        await session.AnswerAsync(new AgentRequest(answer, []), parked, TestContext.Current.CancellationToken);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Assert.Single(connector.Requests);
        Assert.Empty(notices);
        Assert.Equal(parked, session.PausedTurnId);

        await session.RespondAsync(approval, allow: true, TestContext.Current.CancellationToken);
        Assert.Equal("Open on the takeaway or the result?", Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status).Question.Text);
        Assert.Single(connector.Requests);

        await session.AnswerAsync(new AgentRequest(answer, []), parked, TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(section["restartMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);
    }

    /// <summary>#114 R6: declining the approval ends the paused turn cleanly: nothing goes out and the waiting steer is
    /// quoted.</summary>
    [Fact]
    public async Task DecliningTheApprovalEndsThePausedTurn()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release, steer: true);
        var parked = session.PausedTurnId!;
        connector.AuthMethod = "api_key";
        await session.AnswerAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), parked, TestContext.Current.CancellationToken);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;

        await session.RespondAsync(approval, allow: false, TestContext.Current.CancellationToken);
        Assert.IsType<AgentChatSession.SessionStatus.Idle>(session.Status);
        Assert.Null(session.PausedTurnId);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Single(turn => turn.Id == parked).State);
        Assert.Single(connector.Requests);
        Assert.Equal([AgentChatSession.NotSentNotice([section["steerRequest"]!.GetValue<string>()])], notices);
    }

    /// <summary>#114 R1: a paused turn whose row is gone, such as after an earlier snapshot came back, ends at once and quotes
    /// its waiting steer; no answer can reach it.</summary>
    [Fact]
    public async Task APausedTurnWhoseRowIsGoneEnds()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = PausedScript(section);
        var (session, notices) = await PausedQuestion(section, connector, entered, release, steer: true);
        var parked = session.PausedTurnId!;
        var project = session.Project;
        session.UpdateProject(project with { AgentThread = project.AgentThread! with { Turns = [.. project.AgentThread!.Turns.Where(turn => turn.Id != parked)] } });

        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Null(session.PausedTurnId);
        Assert.Equal([AgentChatSession.NotSentNotice([section["steerRequest"]!.GetValue<string>()])], notices);
        await session.AnswerAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), parked, TestContext.Current.CancellationToken);
        Assert.Single(connector.Requests);
    }

    /// <summary>#114 R8: while an answer's check runs, the working aim is the answer's, so Revising follows it.</summary>
    [Fact]
    public async Task TheWorkingAimFollowsTheAnswerBeingChecked()
    {
        var section = Section("answerAfterChange");
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedStatus = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var gated = Gated(new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()), 0);
        var connector = new ScriptedConnector(gated.Script)
        {
            StatusProbe = async (call, _) =>
            {
                if (call != 2) return new ConnectorStatus.Ready();
                checking.TrySetResult();
                await checkedStatus.Task;
                return new ConnectorStatus.Ready();
            },
        };
        var (session, _) = await PausedQuestion(section, connector, gated.Entered, gated.Release);
        var aim = AgentAim.Clip("clip-other");
        var answering = session.AnswerAsync(new AgentRequest("Result", [], aim), session.PausedTurnId!, TestContext.Current.CancellationToken);
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.Equal(aim, session.WorkingAim);
        }
        finally { checkedStatus.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Null(session.WorkingAim);
    }

    /// <summary>Z3: Stop while the answer's request is out ends the resumed turn. The steer that waited behind the question is
    /// dropped and quoted once, the answer that went out is not, and a request the creator queued still goes out.</summary>
    [Fact]
    public async Task StopDuringTheAnswersRequestDropsTheSteerThatWaited()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var queued = Section("steerNotSent")["nextRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();
        var answerReplies = section["answerReplies"]!.AsArray();
        var gated = GatedAt(new[] { section["question"] }.Concat(answerReplies).Concat(answerReplies), 0, 1);
        var connector = new ScriptedConnector(gated.Script);
        var (session, notices) = await PausedQuestion(section, connector, gated.Entered[0], gated.Release[0], steer: true);

        var answering = session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), cancellation);
        await gated.Entered[1].Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SendAsync(new AgentRequest(queued, []), cancellation);
            session.Stop();
        }
        finally { gated.Release[1].TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains(queued, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains(steer, StringComparison.Ordinal));
        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);
    }

    /// <summary>Ollama's status check over a stub server, with the scripted replies for requests (#114 Z9). Status check number
    /// <paramref name="holdCheck"/> waits until the caller's token is cancelled, which the HTTP connector reports as an
    /// <see cref="LlmException"/> of kind Cancelled, as it does against a real server.</summary>
    private static (ILlmConnector Connector, ScriptedConnector Sends, TaskCompletionSource Entered) OllamaHoldingCheck(JsonNode?[] replies, int holdCheck)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var http = new StubHttp(async (request, _, token) =>
        {
            var path = request.RequestUri!.AbsolutePath;
            if (path.EndsWith("/api/version", StringComparison.Ordinal) && ++checks == holdCheck)
            {
                entered.SetResult();
                await Task.Delay(Timeout.Infinite, token);
            }
            return AiTestSupport.Response(200, path.EndsWith("/api/tags", StringComparison.Ordinal)
                ? "{\"models\":[{\"name\":\"fixture\"}]}" : "{\"version\":\"0.9.0\"}");
        });
        var status = new LlmConnector(ConnectorId.Ollama, AiTestSupport.Catalog(), new HttpClient(http, disposeHandler: false), new MemoryKeys(), new Redactor());
        var sends = new ScriptedConnector(replies, ConnectorId.Ollama);
        return (new HttpStatusConnector(status, sends), sends, entered);
    }

    /// <summary>Checks status over HTTP and sends through the script.</summary>
    private sealed class HttpStatusConnector(ILlmConnector status, ILlmConnector sends) : ILlmConnector
    {
        public ConnectorId Id => status.Id;
        public Task<ConnectorStatus> GetStatusAsync(CancellationToken ct) => status.GetStatusAsync(ct);
        public Task<IReadOnlyList<LlmModel>> GetModelsAsync(bool refresh, CancellationToken ct) => sends.GetModelsAsync(refresh, ct);
        public Task<int?> GetContextTokensAsync(string model, CancellationToken ct) => sends.GetContextTokensAsync(model, ct);
        public Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct) => sends.SendAsync(request, model, ct);
    }

    /// <summary>Z9: over a real HTTP connector, the caller's token cancelled while the answer's Resume checks the connector
    /// reaches the session as the connector's own cancellation. It still ends the parked turn: the answer is dropped and quoted
    /// once, and the next send goes out alone.</summary>
    [Fact]
    public async Task AnAnswerWhoseResumeCheckIsCancelledOverHttpIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var held = OllamaHoldingCheck([section["reviseQuestion"], .. section["nextReplies"]!.AsArray()], holdCheck: 2);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var parked = session.Project.AgentThread!.Turns[^1];
        var answer = section["reviseQuestion"]!["question"]!["answers"]![0]!.GetValue<string>();

        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var answering = session.SendAsync(new AgentRequest(answer, []), caller.Token);
        await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        caller.Cancel();
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Single(turn => turn.Id == parked.Id).State);
        Assert.Equal([AgentChatSession.NotSentNotice([answer])], notices);

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        Assert.Equal(2, held.Sends.Requests.Count);
        Assert.Contains(next, held.Sends.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal(next, session.Project.AgentThread!.Turns[^1].Request.Text);
        Assert.Single(notices);
    }

    /// <summary>Z9: over a real HTTP connector, the caller's token cancelled while a send's first check waits starts nothing,
    /// even though the connector reports it as its own cancellation. A steer accepted meanwhile is dropped and quoted once, and
    /// the next send goes out alone.</summary>
    [Fact]
    public async Task ASteerAcceptedWhileACancelledHttpSendIsCheckedIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var held = OllamaHoldingCheck([.. section["nextReplies"]!.AsArray()], holdCheck: 1);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var notices = new List<string>();
        session.Notice = notices.Add;
        var request = section["initialRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();

        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var sending = session.SendAsync(new AgentRequest(request, []), caller.Token);
        await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.SteerAsync(new AgentRequest(steer, []), cancellation);
        caller.Cancel();
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Empty(held.Sends.Requests);
        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        var sent = Assert.Single(held.Sends.Requests).Instruction;
        Assert.DoesNotContain(steer, sent, StringComparison.Ordinal);
        Assert.DoesNotContain(request, sent, StringComparison.Ordinal);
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
