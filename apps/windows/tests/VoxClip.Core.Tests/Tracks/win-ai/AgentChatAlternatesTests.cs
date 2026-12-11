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
                var threw = false;
                try { _ = await HarnessTools.Call(HarnessTool.ProposeTimeline, args, project, FixtureLoader.SharedRoot, ct: TestContext.Current.CancellationToken); }
                catch (HarnessException) { threw = true; }
                Assert.True(threw, $"Expected invalid case '{name}' to be refused");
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

    [Fact]
    public async Task ARevisionMadeOnlyOfOffersReplacesTheSet()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseQuotesOnly"]!;
        var replies = section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var original = Assert.Single(turn.Changes);
        var oldOffers = turn.Offers.Select(offer => offer.Id).ToHashSet(StringComparer.Ordinal);
        Assert.Equal(2, oldOffers.Count);

        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, original.Id)),
            TestContext.Current.CancellationToken);
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var after = saved.AgentThread!.Turns[0];
        var revised = Assert.Single(after.Changes, change => change.Id == original.Id);
        Assert.Equal(section["expectedVersion"]!.GetValue<int>(), revised.ReviewVersion);
        Assert.Equal(section["expectedLabels"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray(),
            revised.Alternates?.Select(alt => alt.Label).ToArray());
        // The new versions' offers live on the row's own turn, where preview, choose and withdraw look for them.
        var newOffers = (revised.Alternates ?? []).Select(alt => alt.OfferId).OfType<string>().ToArray();
        Assert.Equal(2, newOffers.Length);
        Assert.All(newOffers, id => Assert.Contains(after.Offers, offer => offer.Id == id && offer.State == AgentOfferState.Offered));
        Assert.All(after.Offers.Where(offer => oldOffers.Contains(offer.Id)), offer => Assert.Equal(AgentOfferState.Declined, offer.State));
        var error = Assert.Throws<AgentTurnException>(() => AgentTurns.ChooseAlternate(saved, turn.Id, revised.Id, "B"));
        Assert.Equal(AgentTurnError.Unavailable, error.Error);
    }

    [Fact]
    public async Task APurchaseStillRunningWhenItsVersionIsWithdrawnKeepsItsReceipt()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["delayedPurchaseAfterWithdraw"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        var offerA = turn.Offers.Single(offer => offer.Id == change.Alternates!.Single(alt => alt.Id == "A").OfferId);
        var offerB = turn.Offers.Single(offer => offer.Id == change.Alternates!.Single(alt => alt.Id == "B").OfferId);
        AgentOffers.Receipt Receipt(string key) => new(section[key]!["assetId"]!.GetValue<string>(),
            decimal.Parse(section[key]!["usd"]!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture));
        var boughtA = AgentOffers.RecordPurchase(session.Project, offerA, Receipt("receiptA"), DateTimeOffset.UnixEpoch);
        // B's purchase started from the offered record and is still running when the creator keeps A, which declines it.
        var keptA = AgentTurns.ChooseAlternate(boughtA, turn.Id, change.Id, "A");
        Assert.Equal(AgentOfferState.Declined, keptA.AgentThread!.Turns[0].Offers.Single(offer => offer.Id == offerB.Id).State);

        var settled = AgentOffers.RecordPurchase(keptA, offerB, Receipt("receiptB"), DateTimeOffset.UnixEpoch);
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(settled));
        var after = saved.AgentThread!.Turns[0];
        var offer = after.Offers.Single(item => item.Id == offerB.Id);
        Assert.Equal(AgentOfferState.Bought, offer.State);
        Assert.Equal(section["receiptB"]!["assetId"]!.GetValue<string>(), offer.AssetId);
        Assert.Equal(decimal.Parse(section["expectedSpentUSD"]!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture),
            AgentOffers.Spent(saved));
        // The withdrawn version does not come back.
        Assert.Null(after.Changes[0].Alternates);
        Assert.Equal(AgentReviewState.Kept, after.ReviewState(after.Changes[0]));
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

    [Fact]
    public async Task PaidVoiceAlternatesQuoteLocallyWithoutSpendingAtDispatch()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["paidVoiceAlternates"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.Equal(2, change.Alternates!.Count);
        Assert.Equal(section["expectedLabels"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray(),
            change.Alternates.Select(alt => alt.Label).ToArray());
        Assert.All(change.Alternates, alt => Assert.NotNull(alt.OfferId));
        Assert.Equal(2, turn.Offers.Count);
        Assert.All(turn.Offers, offer => Assert.Equal(AgentOfferState.Offered, offer.State));
        // Cannot keep an ungenerated paid alternate before buying it.
        var error = Assert.Throws<AgentTurnException>(() => AgentTurns.ChooseAlternate(session.Project, turn.Id, change.Id, "B"));
        Assert.Equal(AgentTurnError.Unavailable, error.Error);
    }

    /// <summary>Parity (#114): a music version whose bed must be made is a priced offer on both Cores, quoted on the story clip's
    /// rendered parts.</summary>
    [Fact]
    public async Task APaidBedMusicVersionIsQuotedOnTheClipsRenderedParts()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["paidBedMusicVersions"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var offer = Assert.Single(turn.Offers);
        Assert.Equal(AgentOfferKind.GenerateMusic, offer.Kind);
        Assert.Equal(section["expectedQuoteUSD"]!.GetValue<string>(), offer.QuoteUSD);
        var version = section["expectedOfferVersion"]!.GetValue<string>();
        var versions = Assert.Single(turn.Changes).Alternates!;
        Assert.Equal([version], versions.Where(alt => alt.OfferId is not null).Select(alt => alt.Id));
        Assert.Equal(offer.Id, versions.Single(alt => alt.Id == version).OfferId);
    }

    private sealed record PaidVoiceSetup(Project Project, string TurnId, string ChangeId, IReadOnlyDictionary<string, AgentOffer> Offers,
        JsonNode Asset, JsonNode Segment)
    {
        public string AssetId => Asset["id"]!.GetValue<string>();
        public string SegmentId => Segment["id"]!.GetValue<string>();

        /// <summary>The project after Rewrite placed the synthetic take on top of <paramref name="project"/>.</summary>
        public Project Placed(Project project)
        {
            var wire = JsonNode.Parse(ProjectSerialization.Serialize(project))!;
            wire["voiceLab"]!["assets"]!.AsArray().Add(Asset.DeepClone());
            wire["voiceLab"]!["segments"]!.AsArray().Add(Segment.DeepClone());
            return ProjectSerialization.Deserialize(wire.ToJsonString());
        }

        public Project Buy(string letter, Project project) => AgentOffers.RecordPurchase(project, Offers[letter],
            new AgentOffers.Receipt(AssetId, decimal.Parse(Offers[letter].QuoteUSD, System.Globalization.CultureInfo.InvariantCulture)),
            DateTimeOffset.UnixEpoch, continuingRewrite: true);
    }

    private static async Task<PaidVoiceSetup> PaidVoiceSetupAsync()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["paidVoiceAlternates"]!;
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        var offers = change.Alternates!.ToDictionary(alt => alt.Id, alt => turn.Offers.Single(offer => offer.Id == alt.OfferId));
        return new PaidVoiceSetup(session.Project, turn.Id, change.Id, offers, section["placedTakeB"]!["asset"]!, section["placedTakeB"]!["segment"]!);
    }

    /// <summary>#114 S3: Use Takes on version B's tagged Rewrite session binds the placed take as B's patch, without a separate
    /// edit, so preview, Keep B and per-change Undo play the bought take.</summary>
    [Fact]
    public async Task ABoughtVoiceTakeBecomesItsVersionForPreviewKeepAndUndo()
    {
        var setup = await PaidVoiceSetupAsync();
        var bought = setup.Buy("B", setup.Project);
        var bound = AgentTurns.BindAlternateTake(bought, setup.Placed(bought), setup.TurnId, setup.ChangeId, "B");
        // A still plays; B holds the take; the asset stays in the project and on the offer.
        Assert.Empty(bound.VoiceLab.Segments);
        Assert.Contains(bound.VoiceLab.Assets!, asset => asset.Id == setup.AssetId);
        var row = bound.AgentThread!.Turns[0].Changes[0];
        Assert.Equal("A", row.ChosenAlternate);
        Assert.Empty(row.Patch);
        Assert.Contains(row.Alternates!.Single(alt => alt.Id == "B").Patch, patch => patch.Path == "/voiceLab/segments[id=vl-alt-b]");
        var offer = bound.AgentThread.Turns[0].Offers.Single(item => item.Id == setup.Offers["B"].Id);
        Assert.Equal(AgentOfferState.Bought, offer.State);
        Assert.Equal(setup.AssetId, offer.AssetId);

        var preview = AgentTurns.PreviewAlternate(bound, setup.TurnId, setup.ChangeId, "B");
        Assert.Equal([setup.SegmentId], preview.VoiceLab.Segments.Select(segment => segment.Id));
        var kept = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(
            AgentTurns.ChooseAlternate(bound, setup.TurnId, setup.ChangeId, "B")));
        Assert.Equal([setup.SegmentId], kept.VoiceLab.Segments.Select(segment => segment.Id));
        Assert.Null(kept.AgentThread!.Turns[0].Changes[0].Alternates);
        var undone = AgentTurns.Undo(kept, AgentTurns.PlanUndo(kept, setup.TurnId, setup.ChangeId));
        Assert.Empty(undone.VoiceLab.Segments);
        Assert.Contains(undone.VoiceLab.Assets!, asset => asset.Id == setup.AssetId);
        Assert.Equal(AgentOfferState.Bought, undone.AgentThread!.Turns[0].Offers.Single(item => item.Id == setup.Offers["B"].Id).State);
    }

    /// <summary>Binding the version that plays puts its take in the project at once, in the same step.</summary>
    [Fact]
    public async Task BindingThePlayingVersionPlaysItsTake()
    {
        var setup = await PaidVoiceSetupAsync();
        var bought = setup.Buy("A", setup.Project);
        var bound = AgentTurns.BindAlternateTake(bought, setup.Placed(bought), setup.TurnId, setup.ChangeId, "A");
        Assert.Equal([setup.SegmentId], bound.VoiceLab.Segments.Select(segment => segment.Id));
        var row = bound.AgentThread!.Turns[0].Changes[0];
        Assert.Equal(row.Alternates!.Single(alt => alt.Id == "A").Patch, row.Patch);
        Assert.Contains(row.Patch, patch => patch.Path == "/voiceLab/segments[id=vl-alt-b]");
        var undone = AgentTurns.Undo(bound, AgentTurns.PlanUndo(bound, setup.TurnId, setup.ChangeId));
        Assert.Empty(undone.VoiceLab.Segments);
    }

    /// <summary>S8 with a take: a version withdrawn while its take was made keeps the receipt and asset, and nothing is bound.</summary>
    [Fact]
    public async Task ATakeForAWithdrawnVersionIsNotBoundAndKeepsItsReceipt()
    {
        var setup = await PaidVoiceSetupAsync();
        var boughtB = setup.Buy("B", setup.Project);
        var placed = setup.Placed(boughtB);
        var bound = AgentTurns.BindAlternateTake(boughtB, placed, setup.TurnId, setup.ChangeId, "B");
        var keptB = AgentTurns.ChooseAlternate(bound, setup.TurnId, setup.ChangeId, "B");
        var lateA = setup.Buy("A", keptB);
        var error = Assert.Throws<AgentTurnException>(() =>
            AgentTurns.BindAlternateTake(lateA, placed, setup.TurnId, setup.ChangeId, "A"));
        Assert.Equal(AgentTurnError.Unavailable, error.Error);
        Assert.Equal(AgentTurns.WithdrawnTake, error.Message);
        Assert.Equal(AgentOfferState.Bought, lateA.AgentThread!.Turns[0].Offers.Single(item => item.Id == setup.Offers["A"].Id).State);
    }
}
