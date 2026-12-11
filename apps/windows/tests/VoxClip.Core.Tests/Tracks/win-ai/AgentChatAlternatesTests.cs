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

    /// <summary>#114 T4: a Revise turn aimed at a version row protects it while it runs (<c>RevisingAims</c>). A revision
    /// whose row was kept anyway before it arrived is refused as stale, and the kept row stays as the creator left it.</summary>
    [Fact]
    public async Task ARevisionOfARowKeptWhileItRanIsRefusedAsStale()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseAfterKeep"]!;
        var cancellation = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        static RawCompletion Completion(JsonNode reply, string model) => new(null, reply.DeepClone(), model, new StopKind.Complete(), null, null);
        var revision = section["reviseReplies"]![0]!;
        var script = section["initialReplies"]!.AsArray()
            .Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model))))
            .Append(async (_, model, token) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(token);
                return Completion(revision, model);
            }).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(script), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var row = Assert.Single(turn.Changes);
        Assert.Equal(2, row.Alternates?.Count);

        var revising = session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, row.Id)),
            cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Project kept;
        try
        {
            // While T2 runs, the row it revises is protected; the apps disable its Keep, choose and Undo with this reason.
            Assert.Equal([AgentAim.Change(turn.Id, row.Id)], session.RevisingAims);
            Assert.Equal(AgentTurns.WaitForTurn, section["expectedWait"]!.GetValue<string>());
            // A race the guard prevents: the creator keeps A before the revision arrives.
            kept = AgentTurns.ChooseAlternate(session.Project, turn.Id, row.Id, section["keep"]!.GetValue<string>());
            session.UpdateProject(kept);
        }
        finally { release.TrySetResult(); }
        await revising.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        var after = Assert.Single(session.Project.AgentThread!.Turns[0].Changes);
        Assert.Equal(JsonSerializer.Serialize(kept.AgentThread!.Turns[0].Changes[0]), JsonSerializer.Serialize(after));
        Assert.Null(after.Alternates);
        Assert.Equal(AgentReviewState.Kept, after.Review);
        Assert.Equal(section["expectedStartWordId"]!.GetValue<string>(), session.Project.Edits.Clips[0].Parts![0].StartWordId);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        Assert.Contains(session.Project.AgentThread!.Turns[^1].Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
        Assert.Empty(session.RevisingAims);
    }

    [Fact]
    public async Task ChoosingWaitsWhileTheTurnCanStillPublish()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["chooseWhileParked"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.Equal(2, change.Alternates!.Count);
        // Parked on a question, the turn can still publish a checkpoint over a choice made now.
        Assert.Equal(turn.Id, session.PublishingTurnId);
        var error = Assert.Throws<AgentTurnException>(() =>
            AgentTurns.ChooseAlternate(session.Project, turn.Id, change.Id, "B", session.PublishingTurnId));
        Assert.Equal(AgentTurnError.Unavailable, error.Error);
        Assert.Equal(section["expectedRefusal"]!.GetValue<string>(), error.Message);

        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Null(session.PublishingTurnId);
        var kept = AgentTurns.ChooseAlternate(session.Project, turn.Id, change.Id, "B", session.PublishingTurnId);
        Assert.Equal(section["hookBStartWordId"]!.GetValue<string>(), kept.Edits.Clips[0].Parts![0].StartWordId);
    }

    /// <summary>#114 V1: a Revise turn that fails holds nothing, even though it is saved for a retry. A retry after the row was
    /// kept is refused as stale, and the kept row stays.</summary>
    [Fact]
    public async Task AFailedRevisionHoldsNothingAndItsRetryAfterAKeepIsRefused()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseAfterKeep"]!;
        var cancellation = TestContext.Current.CancellationToken;
        static RawCompletion Completion(JsonNode reply, string model) => new(null, reply.DeepClone(), model, new StopKind.Complete(), null, null);
        var revision = section["reviseReplies"]![0]!;
        var script = section["initialReplies"]!.AsArray()
            .Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model))))
            .Append((_, _, _) => Task.FromException<RawCompletion>(new InvalidOperationException("The scripted connector failed.")))
            .Append((_, model, _) => Task.FromResult(Completion(revision, model))).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(script), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var row = Assert.Single(turn.Changes);

        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, row.Id)), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Failed>(session.Status);
        // The failed turn can't publish until it is retried, so the row is free.
        Assert.Null(session.PublishingTurnId);
        Assert.Empty(session.RevisingAims);
        var kept = AgentTurns.ChooseAlternate(session.Project, turn.Id, row.Id, section["keep"]!.GetValue<string>(), session.PublishingTurnId);
        session.UpdateProject(kept);

        await session.ResumeAsync(ct: cancellation);
        var after = session.Project.AgentThread!.Turns[0].Changes[0];
        Assert.Equal(JsonSerializer.Serialize(kept.AgentThread!.Turns[0].Changes[0]), JsonSerializer.Serialize(after));
        Assert.Equal(AgentReviewState.Kept, after.Review);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        Assert.Contains(session.Project.AgentThread!.Turns[^1].Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
    }

    /// <summary>#114 V1: Stop on a Revise turn parked on a question ends the turn and its hold; the turn's transcript stays.</summary>
    [Fact]
    public async Task StopOnAParkedRevisionEndsItsHold()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseAfterKeep"]!;
        var cancellation = TestContext.Current.CancellationToken;
        var replies = new JsonArray([.. section["initialReplies"]!.AsArray().Select(reply => reply!.DeepClone()), section["reviseQuestion"]!.DeepClone()]);
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var row = Assert.Single(turn.Changes);
        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, row.Id)), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var parked = session.Project.AgentThread!.Turns[^1];
        Assert.Equal([AgentAim.Change(turn.Id, row.Id)], session.RevisingAims);

        session.Stop();
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Null(session.PublishingTurnId);
        Assert.Empty(session.RevisingAims);
        var stopped = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(parked.Id, stopped.Id);
        Assert.Equal(parked.Summary, stopped.Summary);
        Assert.Equal(AgentTurnState.Stopped, stopped.State);
        _ = AgentTurns.ChooseAlternate(session.Project, turn.Id, row.Id, "B", session.PublishingTurnId);
    }

    /// <summary>#114 V3: a steer holds its new row from the moment it is accepted. Keeping that row before the steer goes out
    /// makes the steered revision stale: it is refused and the kept row stays.</summary>
    [Fact]
    public async Task ARowKeptBetweenSteerAcceptanceAndConsumptionIsNotRevised()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["steerAfterKeep"]!;
        var cancellation = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        static RawCompletion Completion(JsonNode reply, string model) => new(null, reply.DeepClone(), model, new StopKind.Complete(), null, null);
        var revise = section["reviseReplies"]!.AsArray();
        var script = section["initialReplies"]!.AsArray().Concat(section["musicReplies"]!.AsArray())
            .Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model))))
            .Append(async (_, model, token) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(token);
                return Completion(revise[0]!, model);
            })
            .Append((_, model, _) => Task.FromResult(Completion(revise[1]!, model))).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(script), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await session.SendAsync(new AgentRequest(section["musicRequest"]!.GetValue<string>(), []), cancellation);
        var turns = session.Project.AgentThread!.Turns;
        var hook = turns[0].Changes[0];
        var musicTurn = turns[^1];
        var music = Assert.Single(musicTurn.Changes);

        var revising = session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turns[0].Id, hook.Id)),
            cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Project kept;
        try
        {
            await session.SteerAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(musicTurn.Id, music.Id)),
                cancellation);
            // Until the steer goes out, both the current aim and the steered row are held.
            Assert.Equal([AgentAim.Change(turns[0].Id, hook.Id), AgentAim.Change(musicTurn.Id, music.Id)], session.RevisingAims);
            // A race the hold prevents: the creator keeps the steered row before the steer goes out.
            kept = AgentTurns.KeepChange(session.Project, musicTurn.Id, music.Id);
            session.UpdateProject(kept);
        }
        finally { release.TrySetResult(); }
        await revising.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        var after = session.Project.AgentThread!.Turns.Single(turn => turn.Id == musicTurn.Id).Changes[0];
        Assert.Equal(JsonSerializer.Serialize(kept.AgentThread!.Turns.Single(turn => turn.Id == musicTurn.Id).Changes[0]), JsonSerializer.Serialize(after));
        Assert.Equal(AgentReviewState.Kept, after.Review);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        Assert.Contains(session.Project.AgentThread!.Turns[^1].Steps, step => !step.Ok && step.Digest.Contains(refusal, StringComparison.Ordinal));
    }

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
