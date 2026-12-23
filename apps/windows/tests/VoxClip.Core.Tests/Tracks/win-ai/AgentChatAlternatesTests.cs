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
    public void TheModelReadsTheTimelineShapeOnce()
    {
        var file = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "schemas", "agent-tools.schema.json"));
        var proposal = HarnessToolDefinition.AgentDefinitions(FixtureLoader.SharedRoot)
            .Single(tool => tool?["name"]?.GetValue<string>() == "propose_timeline")!["inputSchema"]!;
        static int Timelines(string text) => text.Split("VoxClip harness timeline v2").Length - 1;
        Assert.Equal(4, Timelines(file));
        Assert.Equal(2, Timelines(proposal.ToJsonString()));
        var branches = proposal["oneOf"]!.AsArray();
        var shape = HarnessToolDefinition.AlternateShape(FixtureLoader.SharedRoot);
        foreach (var timeline in new[] { branches[0]!, branches[1]!["properties"]!["timelines"]!["items"]! })
        {
            var alternates = timeline["properties"]!["alternates"]!;
            Assert.Equal(2, alternates["maxItems"]!.GetValue<int>());
            Assert.Equal(shape, alternates["items"]!["description"]!.GetValue<string>());
            Assert.Null(alternates["items"]!["properties"]);
        }
        // #114 D1: the description names every key the schema file lets the holding timeline carry and a version can't, so a
        // later schema change can't widen the gap unnoticed.
        var full = JsonNode.Parse(file)!["$defs"]!["propose_timeline"]!["oneOf"]!.AsArray();
        static HashSet<string> Keys(JsonNode node) => [.. node["properties"]!.AsObject().Select(pair => pair.Key)];
        var excluded = new HashSet<string>(StringComparer.Ordinal);
        foreach (var parent in new[] { full[0]!, full[1]!["properties"]!["timelines"]!["items"]! })
            excluded.UnionWith(Keys(parent).Except(Keys(parent["properties"]!["alternates"]!["items"]!)));
        // #114 F1: the "with no … of its own" clause names exactly those keys, no more and no fewer.
        var opening = shape.IndexOf("with no ", StringComparison.Ordinal);
        Assert.True(opening >= 0, shape);
        var start = opening + "with no ".Length;
        var end = shape.IndexOf(" of its own", start, StringComparison.Ordinal);
        Assert.True(end > start, shape);
        var named = shape[start..end].Split(", ").SelectMany(part => part.Split(" or ")).ToHashSet(StringComparer.Ordinal);
        Assert.Equal(excluded.Order(StringComparer.Ordinal), named.Order(StringComparer.Ordinal));
    }

    [Fact]
    public void PaidVersionsAreOff() => Assert.False(AgentPaidVersions.GenerationEnabled);

    /// <summary>The whole request the model gets says versions are for free changes only while paid versions are off.</summary>
    [Theory, InlineData(false), InlineData(true)]
    public async Task TheModelIsToldAboutPaidVersionsOnlyWhileTheyAreOn(bool paidVersions)
    {
        using var scope = new PaidVersionsScope(paidVersions);
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/alternates-cases.json"))!;
        var connector = new ScriptedConnector([Done("Nothing to change.")]);
        var session = new AgentChatSession(ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString()), FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new AgentRequest("Give me two ways to open this clip.", []), TestContext.Current.CancellationToken);
        var request = connector.Requests[0];
        var text = request.System + "\n" + request.Instruction;
        Assert.Equal(!paidVersions, text.Contains("only for changes that need no purchase", StringComparison.Ordinal));
        Assert.Equal(!paidVersions, text.Contains("Only for changes that need no purchase: never a voice rewrite or a music bed that must be made.", StringComparison.Ordinal));
        Assert.Equal(paidVersions, text.Contains("Voice rewrites and generated music beds may be offered as versions", StringComparison.Ordinal));
        Assert.Equal(paidVersions, text.Contains("May include voice rewrites or generated music beds", StringComparison.Ordinal));
    }

    /// <summary>A paid version Claude sends anyway: Claude is told why, the turn goes on, and the creator sees no error (as
    /// before #129).</summary>
    [Fact]
    public async Task APaidVersionInAReplyIsRefusedToTheModelOnly()
    {
        var root = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var section = root["paidVoiceABSameSlot"]!;
        var paid = new JsonObject { ["say"] = "Two voice options.", ["calls"] = section["replies"]![0]!["calls"]!.DeepClone(), ["done"] = false };
        var session = new AgentChatSession(ProjectSerialization.Deserialize(root["project"]!.ToJsonString()), FixtureLoader.SharedRoot,
            new ScriptedConnector([paid, Done("I left the opening as it is.")]), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turn = session.Project.AgentThread!.Turns[^1];
        Assert.Empty(turn.Offers);
        Assert.Empty(turn.Changes);
        Assert.NotEqual(AgentTurnState.Failed, turn.State);
        Assert.Contains(turn.Steps, step => !step.Ok && step.Digest.Contains(AgentAlternates.FreeOnly, StringComparison.Ordinal));
        Assert.Equal("I left the opening as it is.", turn.Summary);
    }

    /// <summary>With paid versions off (0.1.0), a reply that holds one is refused as before #129, in the same words on both
    /// platforms.</summary>
    [Theory, InlineData(false), InlineData(true)]
    public async Task AlternatesValidationVectors(bool paidVersions)
    {
        using var scope = new PaidVersionsScope(paidVersions);
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/alternates-cases.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        foreach (var entry in fixture["cases"]!.AsArray())
        {
            var name = entry!["name"]!.GetValue<string>();
            var valid = entry["valid"]!.GetValue<bool>();
            var args = JsonElement.Parse(entry["args"]!.ToJsonString());
            var refused = paidVersions ? null : entry["offRefusal"]?.GetValue<string>();
            if (valid && refused is null)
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
                var turn = saved.AgentThread!.Turns[^1];
                if (entry["offerKinds"]?.AsArray() is { } expectedKinds)
                {
                    var actualKinds = change.Alternates.Select(alt => alt.OfferId is { } offerId
                        ? turn.Offers.Single(offer => offer.Id == offerId).Kind switch
                        {
                            AgentOfferKind.Revoice => "revoice",
                            AgentOfferKind.GenerateMusic => "generateMusic",
                            AgentOfferKind.Illustration => "illustration",
                            AgentOfferKind.LipSync => "lipSync",
                            AgentOfferKind.MakeItPostable => "makeItPostable",
                            _ => throw new InvalidOperationException(),
                        }
                        : null).ToArray();
                    Assert.Equal(expectedKinds.Select(item => item?.GetValue<string>()).ToArray(), actualKinds);
                }
                if (entry["emptyPatches"]?.AsArray() is { } expectedEmpty)
                    Assert.Equal(expectedEmpty.Select(item => item!.GetValue<bool>()).ToArray(),
                        change.Alternates.Select(alt => alt.Patch.Count == 0).ToArray());
                if (entry["musicQuoteUSD"]?.GetValue<string>() is { } expectedMusicQuote)
                {
                    var musicOffer = turn.Offers.First(offer => offer.Kind == AgentOfferKind.GenerateMusic);
                    Assert.Equal(expectedMusicQuote, musicOffer.QuoteUSD);
                }
                if (entry["musicShapeDuckDb"]?.GetValue<double>() is { } expectedDuckDb)
                {
                    var musicOffer = turn.Offers.First(offer => offer.Kind == AgentOfferKind.GenerateMusic);
                    Assert.Equal(expectedDuckDb, musicOffer.MusicShape?.DuckDb);
                }
            }
            else
            {
                string? refusal = null;
                try { _ = await HarnessTools.Call(HarnessTool.ProposeTimeline, args, project, FixtureLoader.SharedRoot, ct: TestContext.Current.CancellationToken); }
                catch (HarnessException exception) { refusal = exception.Message; }
                Assert.True(refusal is not null, $"Expected invalid case '{name}' to be refused");
                if ((refused ?? entry["refusal"]?.GetValue<string>()) is { } expected) Assert.Equal(expected, refusal);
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
    [Theory, InlineData(false), InlineData(true)]
    public async Task ARevisionMadeOnlyOfOffersIsRefused(bool paidVersions)
    {
        using var scope = new PaidVersionsScope(paidVersions);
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
        var refusal = section[paidVersions ? "expectedRefusal" : "offRefusal"]!.GetValue<string>();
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

    /// <summary>#114 V1, round 8: a Revise turn that asks a question ends there. It is finished with its transcript, nothing
    /// runs, and Stop has nothing to stop.</summary>
    [Fact]
    public async Task ARevisionThatAsksAQuestionEndsItsTurn()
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
        var waiting = Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var asked = session.Project.AgentThread!.Turns[^1];
        Assert.NotEqual(AgentTurnState.Running, asked.State);
        Assert.NotNull(asked.CompletedAt);
        Assert.Null(session.LiveTurnId);
        Assert.Equal(new AgentChatSession.AskedQuestion(AgentChatSession.TurnKey.Of(asked), waiting.Question), session.OpenQuestion);

        session.Stop();
        Assert.Equal(waiting, session.Status);
        Assert.Same(asked, session.Project.AgentThread!.Turns[^1]);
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

    /// <summary>X1, round 8: an answer whose preflight fails never goes out and changes nothing (r16: it waits in the quote,
    /// #112): the question's turn stays as it ended and the question stays answerable, so the next answer goes out as a new
    /// request that carries it.</summary>
    [Fact]
    public async Task AnAnswerWhosePreflightFailedLeavesTheQuestionOpen()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var replies = section["initialReplies"]!.AsArray().Concat(section["musicReplies"]!.AsArray()).Append(section["reviseQuestion"])
            .Concat(section["nextReplies"]!.AsArray()).ToArray();
        var connector = new ScriptedConnector(replies!);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await session.SendAsync(new AgentRequest(section["musicRequest"]!.GetValue<string>(), []), cancellation);
        var turns = session.Project.AgentThread!.Turns;
        var hook = turns[0].Changes[0];
        var music = turns[1].Changes[0];
        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turns[0].Id, hook.Id)),
            cancellation);
        var waiting = Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var revise = session.Project.AgentThread!.Turns[^1];

        connector.Status = new ConnectorStatus.Unavailable("The connector is offline.");
        await session.SendAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turns[1].Id, music.Id)),
            cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(session.Status);
        Assert.Same(revise, session.Project.AgentThread!.Turns[^1]);
        Assert.NotEmpty(session.OpenQuestions);

        connector.Status = new ConnectorStatus.Ready();
        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        var last = session.Project.AgentThread!.Turns[^1];
        Assert.NotEqual(revise.Id, last.Id);
        Assert.Equal(next, last.Request.Text);
        Assert.Contains(AgentChatSession.AnswerMessage(waiting.Question.Text, next), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Same(revise, session.Project.AgentThread!.Turns.Single(turn => turn.Id == revise.Id));
        Assert.Equal(music, session.Project.AgentThread!.Turns.Single(turn => turn.Id == turns[1].Id).Changes[0]);
        // r16 (decision 2): the request whose check failed is in #112's quote, with its reason, to edit or dismiss.
        Assert.Equal([AgentChatSession.NotSentNotice([section["steerRequest"]!.GetValue<string>()])], notices);
        Assert.Equal([AgentChatSession.CheckFailedReason], notices.Reasons);
    }

    /// <summary>X1: a steer accepted while a turn runs is dropped and quoted once when the turn is stopped before it went out.</summary>
    [Fact]
    public async Task ASteerForAStoppedTurnIsDroppedAndQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated(section["initialReplies"]!.AsArray().Concat(section["nextReplies"]!.AsArray()), 0);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(gated.Script), "fixture");
        var notices = new QuotedRequests(session);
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
        var notices = new QuotedRequests(session);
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
        var notices = new QuotedRequests(session);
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

    /// <summary>r17 (R5, MACPATHS1): while a card's answer runs, a sync that drops its row (as a restore can) leaves the
    /// question reading open, but a request is running on its clip: a message typed meanwhile never answers it again.</summary>
    [Fact]
    public async Task ATypedMessageNeverAnswersAQuestionWhoseAnswerRunsAfterASyncDropsItsRow()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated(new[] { section["question"], Done("Opened on the takeaway."), Done("Warmer now.") }, 1);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), [], AgentAim.Clip("clip-main")), cancellation)
            .WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        var card = Assert.Single(session.OpenQuestions);
        var snapshot = session.Project;
        var answering = session.SendAsync(new AgentRequest("Takeaway", [], AgentAim.Clip("clip-main")), cancellation, answering: card.Turn);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            session.UpdateProject(snapshot);
            Assert.Equal([card.Turn], session.OpenQuestions.Select(open => open.Turn));
            Assert.True(session.HasRunningRequests(card.Scope));
            await session.SendAsync(new AgentRequest("Make it warmer.", [], AgentAim.Clip("clip-main")), cancellation);
            // It waits as an ordinary message, not as a second answer to the card.
            Assert.False(session.IsAnswerWaiting(card.Turn));
        }
        finally { gated.Release.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        for (var tries = 0; tries < 500 && connector.Requests.Count < 3; tries++) await Task.Delay(10, cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains("Make it warmer.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>r17 (R6, P7): a question stays on the clip of the request that asked it. A steer to another clip, accepted
    /// while the asking reply was on its way, never went out: it comes back in the quote, and the answer goes to the asking
    /// clip.</summary>
    [Fact]
    public async Task ACrossClipSteerDuringAnAskingReplyLeavesTheQuestionOnItsClip()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated(new[] { section["question"], Done("Opened on the takeaway.") }, 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        var running = session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), [], AgentAim.Clip("clip-main")), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { await session.SteerAsync(new AgentRequest("Make this one louder.", [], AgentAim.Clip("clip-other")), cancellation); }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(["Make this one louder."], notices);
        Assert.Equal([AgentChatSession.AskedFirstReason], notices.Reasons);
        Assert.Equal(AgentAim.Clip("clip-main"), session.Project.AgentThread!.Turns[^1].Request.Aim);
        var open = Assert.Single(session.OpenQuestions);
        Assert.Equal("clip-main", open.Scope.TargetClipId);
        // The card answers on its own clip, as the chat sends it with no chip.
        await session.SendAsync(new AgentRequest("Takeaway", [], AgentAim.Clip(open.Scope.TargetClipId!)), cancellation, answering: open.Turn)
            .WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(AgentAim.Clip("clip-main"), session.Project.AgentThread!.Turns[^1].Request.Aim);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains("Make this one louder.", StringComparison.Ordinal));
        Assert.Empty(session.OpenQuestions);
    }

    /// <summary>r17 (R2, Q5): a between-step check that fails, without Stop, ends the turn before it took its steer. The steer
    /// comes back in the quote with the check's reason and never goes out on its own; the independent message queued behind it
    /// is untouched and is the only one that runs once the agent is ready again.</summary>
    [Fact]
    public async Task AFailedBetweenStepCheckQuotesItsSteerAndTheQueuedMessageRunsOnRecovery()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var looking = Section("steerAfterKeep")["reviseReplies"]!.AsArray()[0];
        var gated = Gated(new[] { looking, Done("Tightened."), Done("Spare.") }, 0);
        var connector = new ScriptedConnector(gated.Script)
        {
            // The first check passes, the one between steps fails, and every later one passes: the agent is back.
            StatusProbe = (call, _) => Task.FromResult<ConnectorStatus>(call == 2
                ? new ConnectorStatus.Unavailable("The connector is offline.")
                : new ConnectorStatus.Ready()),
        };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        var steer = section["steerRequest"]!.GetValue<string>();
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, []), cancellation);
            await session.SendAsync(new AgentRequest("Tighten the ending.", []), cancellation);
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        // The message launches as the turn ends; wait for it to go out, then for the chat to settle.
        for (var tries = 0; tries < 500 && connector.Requests.Count < 2; tries++) await Task.Delay(10, cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([steer], notices);
        Assert.Equal([AgentChatSession.CheckFailedReason], notices.Reasons);
        Assert.False(session.NeedsResume);
        Assert.Empty(session.QueuedRequests);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Tighten the ending.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains(steer, StringComparison.Ordinal));
    }

    /// <summary>r18 V3: a between-step check that throws ends like one that fails. Here the local server's model list has a
    /// malformed entry once (a numeric id), so reading it throws; the steer comes back in the quote with the check's reason,
    /// never goes out on its own, and the independent message queued behind it is the only one that runs on recovery.</summary>
    [Fact]
    public async Task AThrowingBetweenStepCheckQuotesItsSteerAndOnlyTheQueuedMessageRunsOnRecovery()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var looking = Section("steerAfterKeep")["reviseReplies"]!.AsArray()[0];
        var gated = Gated(new[] { looking, Done("Tightened."), Done("Spare.") }, 0);
        var connector = new ScriptedConnector(gated.Script)
        {
            // The first check passes, the one between steps throws reading the malformed entry, and every later one passes.
            StatusProbe = (call, token) =>
            {
                if (call == 2) _ = JsonNode.Parse("""{"data":[{"id":7}]}""")!["data"]![0]!["id"]!.GetValue<string>();
                return Task.FromResult<ConnectorStatus>(new ConnectorStatus.Ready());
            },
        };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        var steer = section["steerRequest"]!.GetValue<string>();
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, []), cancellation);
            await session.SendAsync(new AgentRequest("Tighten the ending.", []), cancellation);
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        // The message launches as the turn ends; wait for it to go out, then for the chat to settle.
        for (var tries = 0; tries < 500 && connector.Requests.Count < 2; tries++) await Task.Delay(10, cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([steer], notices);
        Assert.Equal([AgentChatSession.CheckFailedReason], notices.Reasons);
        Assert.False(session.NeedsResume);
        Assert.Empty(session.QueuedRequests);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Tighten the ending.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains(steer, StringComparison.Ordinal));
    }

    /// <summary>r18 V6: a steer aimed at another clip whose question is open never moves the running row before it goes out.
    /// The between-step check fails, so the steer is quoted, the row keeps the clip its request went out with, and the other
    /// clip's question card stays answerable.</summary>
    [Fact]
    public async Task ASteerThatNeverWentOutLeavesAnotherClipsQuestionAnswerable()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var looking = Section("steerAfterKeep")["reviseReplies"]!.AsArray()[0];
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var gated = Gated(new[] { asking, looking, Done("Tightened.") }, 1);
        var failing = 0;
        var connector = new ScriptedConnector(gated.Script)
        {
            // Every check passes except the one between the running request's steps.
            StatusProbe = (_, _) => Task.FromResult<ConnectorStatus>(Interlocked.Exchange(ref failing, 0) == 1
                ? new ConnectorStatus.Unavailable("The connector is offline.")
                : new ConnectorStatus.Ready()),
        };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        await session.SendAsync(new AgentRequest("Polish the other clip.", [], AgentAim.Clip("clip-other")), cancellation);
        var card = Assert.Single(session.OpenQuestions);
        var request = section["initialRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();
        var running = session.SendAsync(new AgentRequest(request, [], AgentAim.Clip("clip-main")), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, [], AgentAim.Clip("clip-other")), cancellation);
            Interlocked.Exchange(ref failing, 1);
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([steer], notices);
        Assert.Equal([AgentChatSession.CheckFailedReason], notices.Reasons);
        var row = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == request);
        Assert.Equal(AgentAim.Clip("clip-main"), row.Request.Aim);
        Assert.Equal([card.Turn], session.OpenQuestions.Select(open => open.Turn));
        Assert.False(session.HasRunningRequests(card.Scope) || session.HasWaitingRequests(card.Scope));
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain(connector.Requests, sent => sent.Instruction.Contains(steer, StringComparison.Ordinal));
    }

    /// <summary>r20 Z2 (X2): a step's tool call checks against the pending steer's range only for that call. The steer is
    /// quoted when the between-step check fails, so after Continue the run works on its own range again: its timeline
    /// proposal inside the steer's range but outside its own is refused.</summary>
    [Fact]
    public async Task AContinuedRunWorksOnItsOwnRangeNotAQuotedSteers()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-range.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        var rangeA = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var rangeB = AgentAim.Range("clip-aim", 52, 60);
        var reading = JsonNode.Parse("""{"say":"Reading the clips.","calls":[{"tool":"read_clips","args":{}}],"done":false}""")!;
        var outside = new JsonObject { ["say"] = "Fixing it.", ["calls"] = new JsonArray(fixture["outside"]!.DeepClone()), ["done"] = false };
        var gated = Gated(new JsonNode?[] { reading, outside, Done("Done.") }, 0);
        var failing = 0;
        var connector = new ScriptedConnector(gated.Script)
        {
            StatusProbe = (_, _) => Task.FromResult<ConnectorStatus>(Interlocked.Exchange(ref failing, 0) == 1
                ? new ConnectorStatus.Unavailable("The connector is offline.")
                : new ConnectorStatus.Ready()),
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        const string steer = "Fix this part instead.";
        var running = session.SendAsync(rangeA, cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, [], rangeB), cancellation);
            Interlocked.Exchange(ref failing, 1);
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([steer], notices);
        Assert.Single(connector.Requests);
        await session.ResumeAsync(cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        var row = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == rangeA.Text);
        Assert.Equal(rangeA.Aim, row.Request.Aim);
        Assert.False(row.Steps.First(step => step.Tool == "propose_timeline").Ok);
        Assert.Empty(session.Project.Edits.Corrections);
        Assert.DoesNotContain(steer, connector.Requests[1].Instruction, StringComparison.Ordinal);
        // The resumed request points at range A, the aim its row says (r21 AA7).
        var lines = connector.Requests[1].Instruction.Split('\n');
        var pointing = JsonNode.Parse(lines[Array.FindIndex(lines, line => line.StartsWith("The creator is pointing at:", StringComparison.Ordinal)) + 1])!;
        Assert.Equal("range", pointing["kind"]!.GetValue<string>());
        Assert.Equal(rangeA.Aim!.Start, pointing["start"]!.GetValue<double>());
        Assert.Equal(rangeA.Aim!.End, pointing["end"]!.GetValue<double>());
    }

    /// <summary>r19 W1 (AIM2, Astra-W2): a steer aimed at another clip whose question is open stays pending while the step's
    /// read is saved and the next check waits; it never reaches the running row. Mid-turn that clip's card stays answerable,
    /// and an answer typed on it then carries its question. The check fails: the steer is quoted and the row keeps its
    /// clip.</summary>
    [Fact]
    public async Task APendingSteerNeverClosesAnotherClipsQuestionMidTurn()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var reading = JsonNode.Parse("""{"say":"Reading the clips.","calls":[{"tool":"read_clips","args":{}}],"done":false}""")!;
        var gated = Gated(new[] { asking, reading, Done("Made it crisp.") }, 1);
        var armed = 0;
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var released = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(gated.Script)
        {
            // Every check passes at once except the one between the running request's steps, which waits and then fails.
            StatusProbe = async (_, token) =>
            {
                if (Interlocked.Exchange(ref armed, 0) == 0) return new ConnectorStatus.Ready();
                checking.TrySetResult();
                await released.Task.WaitAsync(token);
                return new ConnectorStatus.Unavailable("The connector is offline.");
            },
        };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        await session.SendAsync(new AgentRequest("Polish the other clip.", [], AgentAim.Clip("clip-other")), cancellation);
        var card = Assert.Single(session.OpenQuestions);
        var request = section["initialRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();
        var running = session.SendAsync(new AgentRequest(request, [], AgentAim.Clip("clip-main")), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, [], AgentAim.Clip("clip-other")), cancellation);
            Interlocked.Exchange(ref armed, 1);
        }
        finally { gated.Release.TrySetResult(); }
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            var row = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == request);
            Assert.Equal(["read_clips"], row.Steps.Select(step => step.Tool));
            Assert.Equal(AgentAim.Clip("clip-main"), row.Request.Aim);
            Assert.Equal([card.Turn], session.OpenQuestions.Select(open => open.Turn));
            await session.SendAsync(new AgentRequest("Crisp", [], AgentAim.Clip("clip-other")), cancellation, answering: card.Turn);
        }
        finally { released.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([steer], notices);
        Assert.Equal(AgentAim.Clip("clip-main"), Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == request).Request.Aim);
        Assert.Contains(connector.Requests, sent => sent.Instruction.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", StringComparison.Ordinal));
        Assert.DoesNotContain(connector.Requests, sent => sent.Instruction.Contains(steer, StringComparison.Ordinal));
    }

    /// <summary>#114 I8: Stop wins over the between-step check. Stopped while that check waits, with the sign-in switched to
    /// a key meanwhile, the turn ends stopped: no key approval shows, nothing is left to continue, and no further request
    /// goes out.</summary>
    [Fact]
    public async Task AStopDuringTheBetweenStepCheckWinsOverAKeyApproval()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var looking = Section("steerAfterKeep")["reviseReplies"]!.AsArray()[0];
        var gated = Gated(new[] { looking }.Concat(section["nextReplies"]!.AsArray()), 0);
        var held = HeldCheck(gated.Script, call: 2);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            gated.Release.TrySetResult();
            await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            session.Stop();
            held.Connector.AuthMethod = "api_key";
        }
        finally
        {
            gated.Release.TrySetResult();
            held.Release.TrySetResult();
        }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        await session.ResumeAsync(cancellation);
        Assert.Single(held.Connector.Requests);
    }

    /// <summary>#114 I6: steers behind a question are quoted even when the observer of the question throws. Nothing treats
    /// that as a failed step: the question stays the latest turn and nothing else goes out.</summary>
    [Fact]
    public async Task SteersBehindAQuestionAreQuotedWhenItsObserverThrows()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var steer = section["steerRequest"]!.GetValue<string>();
        var nextReplies = section["nextReplies"]!.AsArray();
        var gated = Gated(new[] { section["reviseQuestion"] }.Concat(nextReplies).Concat(nextReplies), 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, []), cancellation);
            session.OnChange = () =>
            {
                if (session.Status is not AgentChatSession.SessionStatus.Waiting) return;
                session.OnChange = null;
                throw new InvalidOperationException("The observer failed.");
            };
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Null(session.OnChange);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        Assert.Single(connector.Requests);
        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);
        Assert.NotNull(session.OpenQuestion);
    }

    /// <summary>A turn whose request asks a question while steers wait for it (#114 T9).</summary>
    private static async Task<(AgentChatSession Session, ScriptedConnector Connector, QuotedRequests Notices)> QuestionWithSteersBehindIt(
        JsonNode section, params string[] steers)
    {
        var cancellation = TestContext.Current.CancellationToken;
        var nextReplies = section["nextReplies"]!.AsArray();
        var gated = Gated(new[] { section["reviseQuestion"] }.Concat(nextReplies).Concat(nextReplies), 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        var running = session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            foreach (var steer in steers) await session.SteerAsync(new AgentRequest(steer, []), cancellation);
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        Assert.Single(connector.Requests);
        return (session, connector, notices);
    }

    /// <summary>#114 T9, round 8: steers typed while a turn runs go back to the composer, quoted once, when it ends with a
    /// question. Nothing sends later on its own: the answer goes out alone with its question, and so does a later request.</summary>
    [Fact]
    public async Task SteersTypedWhileATurnRunsAreQuotedWhenItEndsWithAQuestion()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var steer = section["steerRequest"]!.GetValue<string>();
        var second = section["nextRequest"]!.GetValue<string>();
        var (session, connector, notices) = await QuestionWithSteersBehindIt(section, steer, second);
        Assert.Equal([AgentChatSession.NotSentNotice([steer, second])], notices);
        Assert.NotNull(session.OpenQuestion);

        var question = section["reviseQuestion"]!["question"]!["text"]!.GetValue<string>();
        var answer = section["reviseQuestion"]!["question"]!["answers"]![0]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(answer, []), cancellation);
        var later = section["musicRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(later, []), cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains(AgentChatSession.AnswerMessage(question, answer), connector.Requests[1].Instruction, StringComparison.Ordinal);
        Assert.Contains(later, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request =>
            request.Instruction.Contains(steer, StringComparison.Ordinal) || request.Instruction.Contains(second, StringComparison.Ordinal));
        Assert.Equal([section["initialRequest"]!.GetValue<string>(), answer, later], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));
        Assert.Single(notices);
    }

    /// <summary>Y4: the caller's token cancelled while a send's first check waits, which then says ready, never sends that
    /// request. r16 (decision 2): it is removed with its saved row and quoted once; a steer accepted meanwhile is its own
    /// request (#112) and goes out, and the next send goes out after it.</summary>
    [Fact]
    public async Task ASteerAcceptedWhileACancelledSendIsCheckedGoesOutAndTheSendIsQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var replies = section["nextReplies"]!.AsArray().Concat(section["nextReplies"]!.AsArray())
            .Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply!, model))));
        var held = HeldCheck(replies.ToArray(), call: 1, honorsToken: false);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var notices = new QuotedRequests(session);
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
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([AgentChatSession.NotSentNotice([request])], notices);
        Assert.Empty(session.QueuedRequests);
        Assert.False(session.NeedsResume);
        var first = Assert.Single(held.Connector.Requests);
        Assert.Contains(steer, first.Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(request, first.Instruction, StringComparison.Ordinal);
        Assert.Equal([steer], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        Assert.Equal(2, held.Connector.Requests.Count);
        Assert.DoesNotContain(request, held.Connector.Requests[^1].Instruction, StringComparison.Ordinal);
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

    /// <summary>A turn that ended on <c>answerAfterChange</c>'s question, with a steer typed while it ran when
    /// <paramref name="steer"/> is set. The first reply is the first gate.</summary>
    private static async Task<(AgentChatSession Session, QuotedRequests Notices)> AskAsync(
        JsonNode section, ScriptedConnector connector, TaskCompletionSource entered, TaskCompletionSource release, bool steer = false)
    {
        var cancellation = TestContext.Current.CancellationToken;
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        var running = session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { if (steer) await session.SteerAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), []), cancellation); }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        return (session, notices);
    }

    private static (ScriptedConnector Connector, TaskCompletionSource Entered, TaskCompletionSource Release) AskedScript(JsonNode section,
        bool images = false)
    {
        var gated = Gated(new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()), 0);
        return (new ScriptedConnector(gated.Script) { SupportsImages = images }, gated.Entered, gated.Release);
    }

    /// <summary>Two turns are the same when they serialize the same.</summary>
    private static void AssertSameTurn(AgentTurn expected, AgentTurn actual) =>
        Assert.Equal(JsonSerializer.Serialize(expected), JsonSerializer.Serialize(actual));

    /// <summary>#114 round 8 (control): with nothing changed, the answer is a new request that carries the question. The
    /// question's turn stays as it ended and nothing is quoted.</summary>
    [Fact]
    public async Task AnAnswerIsANewRequestThatCarriesTheQuestion()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = AskedScript(section);
        var (session, notices) = await AskAsync(section, connector, entered, release);
        var asked = session.Project.AgentThread!.Turns[^1];
        var answer = section["answer"]!.GetValue<string>();

        await session.SendAsync(new AgentRequest(answer, []), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(section["answerMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(2, turns.Count);
        AssertSameTurn(asked, turns[0]);
        Assert.Equal(answer, turns[^1].Request.Text);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Empty(notices);
    }

    /// <summary>#114 round 8: an answer after an edit is built from the edited project: its request differs from the same
    /// answer's without the edit. Nothing restarts and nothing is dropped: the question's turn stays as it ended, the edit
    /// stays, and the answer carries the question.</summary>
    [Fact]
    public async Task AnAnswerAfterAnEditIsBuiltFromTheEditedProject()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var answer = section["answer"]!.GetValue<string>();
        var (control, controlEntered, controlRelease) = AskedScript(section);
        var (unchanged, _) = await AskAsync(section, control, controlEntered, controlRelease);
        await unchanged.SendAsync(new AgentRequest(answer, []), cancellation);

        var (connector, entered, release) = AskedScript(section);
        var (session, notices) = await AskAsync(section, connector, entered, release);
        var asked = session.Project.AgentThread!.Turns[^1];
        var project = session.Project;
        var cut = section["cutWordId"]!.GetValue<string>();
        session.UpdateProject(project with { Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, cut] } });
        await session.SendAsync(new AgentRequest(answer, []), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(section["answerMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.NotEqual(control.Requests[^1].Instruction, connector.Requests[^1].Instruction);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(2, turns.Count);
        AssertSameTurn(asked, turns[0]);
        Assert.Equal(answer, turns[^1].Request.Text);
        Assert.Contains(cut, session.Project.Edits.CutWordIds);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Empty(notices);
    }

    /// <summary>#114 R2, round 8: the question can be answered only while its turn is the thread's latest: not while the
    /// answer is out, and not after it.</summary>
    [Fact]
    public async Task TheQuestionCanBeAnsweredOnlyWhileItsTurnIsTheLatest()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = GatedAt(new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()), 0, 1);
        var connector = new ScriptedConnector(gated.Script);
        var (session, _) = await AskAsync(section, connector, gated.Entered[0], gated.Release[0]);
        var asked = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(asked.Id, session.OpenQuestion?.Turn.Id);
        var answering = session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), cancellation);
        await gated.Entered[1].Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { Assert.Null(session.OpenQuestion); }
        finally { gated.Release[1].TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Null(session.OpenQuestion);
    }

    /// <summary>The project with one more clip that a Find Clips run recorded as its own turn after the question (#114 Z13).</summary>
    private static Project WithAFindClipsRun(Project project)
    {
        var clip = project.Edits.Clips[0] with { Id = "clip-found" };
        var next = AgentClipReference.RecordProposal(project with { Edits = project.Edits with { Clips = [.. project.Edits.Clips, clip] } },
            project, "Find Clips", AgentMode.Propose);
        Assert.Equal(AgentTurnKind.Run, next.AgentThread!.Turns[^1].Kind);
        return next;
    }

    /// <summary>#114 round 8: a Find Clips run recorded after the question is a later request, so the question closes. The
    /// next message goes out as an ordinary request without it, and the question's turn stays as it ended.</summary>
    [Fact]
    public async Task AFindClipsRunAfterTheQuestionClosesIt()
    {
        var section = Section("answerAfterChange");
        var (connector, entered, release) = AskedScript(section);
        var (session, notices) = await AskAsync(section, connector, entered, release);
        var asked = session.Project.AgentThread!.Turns[^1];
        session.UpdateProject(WithAFindClipsRun(session.Project));
        Assert.Null(session.OpenQuestion);

        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain(section["answerMessage"]!.GetValue<string>(), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal([AgentTurnKind.Agent, AgentTurnKind.Run, AgentTurnKind.Agent], turns.Select(turn => turn.Kind));
        AssertSameTurn(asked, turns[0]);
        Assert.Empty(notices);
    }

    /// <summary>A picture mark on the replay project's first clip, at its first word.</summary>
    private static AgentAim MarkOnFirstClip(Project project)
    {
        var clip = project.Edits.Clips[0];
        var word = ProjectClock.Build(project).Words.First(word => word.Id == clip.StartWordId);
        return new AgentAim(AgentAimKind.Mark, ClipId: clip.Id, Seconds: 0, RecordingKey: project.Media.Source.FootageKey,
            Shape: new FrameMark(FrameMarkKind.Box, X: 0.25, Y: 0.25, W: 0.5, H: 0.5), SourceSeconds: word.Start + 0.05);
    }

    /// <summary>#114 T5, round 8: an answer with a picture mark, a word selection and a second clip meets the key approval. It
    /// waits in the queue as it was sent, and after Allow the request that goes out carries all three and the question.</summary>
    [Fact]
    public async Task AnAnswersMarkWordsAndClipGoOutAfterTheKeyApproval()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var (connector, entered, release) = AskedScript(section, images: true);
        var (session, notices) = await AskAsync(section, connector, entered, release);
        session.MarkedFrame = async (_, _) =>
        {
            await Task.Yield();
            return new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        };
        var project = session.Project;
        var clip = project.Edits.Clips[0];
        var other = project.Edits.Clips.First(candidate => candidate.Id != clip.Id);
        AgentContext[] context = [new(AgentContextKind.Words, ClipId: clip.Id, StartWordId: clip.StartWordId, EndWordId: clip.StartWordId),
                                  new(AgentContextKind.Clip, ClipId: other.Id)];
        var mark = MarkOnFirstClip(project);
        var answer = new AgentRequest(section["answer"]!.GetValue<string>(), context, mark);
        connector.AuthMethod = "api_key";
        await session.SendAsync(answer, cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Assert.Single(connector.Requests);

        await session.RespondAsync(approval, allow: true, cancellation);
        Assert.Equal(2, connector.Requests.Count);
        var sent = connector.Requests[^1];
        Assert.Contains(section["answerMessage"]!.GetValue<string>(), sent.Instruction, StringComparison.Ordinal);
        Assert.Contains("\"kind\":\"words\"", sent.Instruction, StringComparison.Ordinal);
        Assert.NotEmpty(sent.Images);
        var saved = session.Project.AgentThread!.Turns[^1].Request;
        Assert.Equal(answer.Text, saved.Text);
        Assert.Equal(context, saved.Context);
        Assert.Equal(mark.ResolvingMark(session.Project), saved.Aim);
        Assert.Empty(notices);
    }

    /// <summary>#114 round 8: declining the key approval sends nothing and changes nothing: the question's turn stays as it
    /// ended and the question stays open. r16 (decision 5): Not Now drops nothing, so the answer waits for Run on with its
    /// question (#112).</summary>
    [Fact]
    public async Task DecliningTheKeyApprovalLeavesTheQuestionOpen()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var (connector, entered, release) = AskedScript(section);
        var (session, notices) = await AskAsync(section, connector, entered, release);
        var asked = session.Project.AgentThread!.Turns[^1];
        connector.AuthMethod = "api_key";
        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;

        await session.RespondAsync(approval, allow: false, cancellation);
        Assert.Null(session.NeededApproval);
        Assert.Single(connector.Requests);
        // r16: the answer waits as a saved queued row after the asking turn (#112).
        AssertSameTurn(asked, session.Project.AgentThread!.Turns.Single(turn => turn.Id == asked.Id));
        var card = Assert.Single(session.OpenQuestions);
        Assert.Equal([section["answer"]!.GetValue<string>()], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.IsAnswerWaiting(card.Turn) && session.NeedsResume);
        Assert.Empty(notices);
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
        var (session, _) = await AskAsync(section, connector, gated.Entered, gated.Release);
        var aim = AgentAim.Clip("clip-other");
        var answering = session.SendAsync(new AgentRequest("Result", [], aim), TestContext.Current.CancellationToken);
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.Equal(aim, session.WorkingAim);
        }
        finally { checkedStatus.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Null(session.WorkingAim);
    }

    /// <summary>Z3, round 8: Stop while the answer's request is out ends the answer's turn, and the steer quoted when the
    /// question ended never goes out. r16 (decision 5): a request the creator queued waits behind Run on (#112), then goes
    /// out.</summary>
    [Fact]
    public async Task StopDuringTheAnswersRequestKeepsTheQueuedRequest()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var queued = Section("steerNotSent")["nextRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();
        var answerReplies = section["answerReplies"]!.AsArray();
        var gated = GatedAt(new[] { section["question"] }.Concat(answerReplies).Concat(answerReplies), 0, 1);
        var connector = new ScriptedConnector(gated.Script);
        var (session, notices) = await AskAsync(section, connector, gated.Entered[0], gated.Release[0], steer: true);
        Assert.Equal([section["expectedNotice"]!.GetValue<string>()], notices);

        var answering = session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), cancellation);
        await gated.Entered[1].Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SendAsync(new AgentRequest(queued, []), cancellation);
            session.Stop();
        }
        finally { gated.Release[1].TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Equal([queued], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.NeedsResume);
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains(queued, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains(steer, StringComparison.Ordinal));
        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);
    }

    /// <summary>#114 round 8 (control): a preview build saved a turn waiting on its question as running. It loads ended, with
    /// the question in its transcript, and an answer typed after it goes out as a new request with that transcript.</summary>
    [Fact]
    public async Task APreviewFileWithAWaitingQuestionLoadsEndedAndCanBeAnswered()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var (asking, entered, release) = AskedScript(section);
        var (session, _) = await AskAsync(section, asking, entered, release);
        var thread = session.Project.AgentThread!;
        var saved = session.Project with
        {
            AgentThread = thread with { Turns = [.. thread.Turns.SkipLast(1), thread.Turns[^1] with { State = AgentTurnState.Running, CompletedAt = null }] },
        };
        var path = Path.Combine(Path.GetTempPath(), $"preview-{Guid.NewGuid():N}.voxclip");
        try
        {
            await File.WriteAllTextAsync(path, ProjectSerialization.Serialize(saved), cancellation);
            var loaded = (await new ProjectStore().LoadAsync(path, cancellation)).Project;
            var waiting = loaded.AgentThread!.Turns[^1];
            Assert.Equal(AgentTurnState.Stopped, waiting.State);
            Assert.False(string.IsNullOrEmpty(waiting.Summary));

            var connector = new ScriptedConnector([.. section["answerReplies"]!.AsArray()]);
            var reopened = new AgentChatSession(loaded, FixtureLoader.SharedRoot, connector, "fixture");
            var answer = section["answer"]!.GetValue<string>();
            await reopened.SendAsync(new AgentRequest(answer, []), cancellation);
            var sent = Assert.Single(connector.Requests);
            Assert.Contains(waiting.Summary, sent.Instruction, StringComparison.Ordinal);
            Assert.Equal([waiting.Id, "t2"], reopened.Project.AgentThread!.Turns.Select(turn => turn.Id));
            Assert.Equal(answer, reopened.Project.AgentThread!.Turns[^1].Request.Text);
            Assert.IsType<AgentChatSession.SessionStatus.Finished>(reopened.Status);
        }
        finally { File.Delete(path); }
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

    /// <summary>Z9: over a real HTTP connector, the caller's token cancelled while a send's first check waits never sends that
    /// request, even though the connector reports it as its own cancellation. r16 (decision 2): it is removed with its saved
    /// row and quoted once; a steer accepted meanwhile is its own request (#112) and goes out, and the next send goes out
    /// after it.</summary>
    [Fact]
    public async Task ASteerAcceptedWhileACancelledHttpSendIsCheckedGoesOutAndTheSendIsQuoted()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var held = OllamaHoldingCheck([.. section["nextReplies"]!.AsArray(), .. section["nextReplies"]!.AsArray()], holdCheck: 1);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture");
        var notices = new QuotedRequests(session);
        var request = section["initialRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();

        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var sending = session.SendAsync(new AgentRequest(request, []), caller.Token);
        await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.SteerAsync(new AgentRequest(steer, []), cancellation);
        caller.Cancel();
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([AgentChatSession.NotSentNotice([request])], notices);
        Assert.Empty(session.QueuedRequests);
        var first = Assert.Single(held.Sends.Requests).Instruction;
        Assert.Contains(steer, first, StringComparison.Ordinal);
        Assert.DoesNotContain(request, first, StringComparison.Ordinal);
        Assert.Equal([steer], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));

        var next = section["nextRequest"]!.GetValue<string>();
        await session.SendAsync(new AgentRequest(next, []), cancellation);
        Assert.Equal(2, held.Sends.Requests.Count);
        Assert.DoesNotContain(request, held.Sends.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal(next, session.Project.AgentThread!.Turns[^1].Request.Text);
        Assert.Single(notices);
    }

    private static JsonObject Done(string say) => new() { ["say"] = say, ["calls"] = new JsonArray(), ["done"] = true };

    /// <summary>#114 V1: a turn that asks saves its question in the summary, even when what Claude said is about something
    /// else, so a reloaded transcript and a typed answer's history hold the real question.</summary>
    [Fact]
    public async Task AQuestionTurnSavesTheQuestionItAsked()
    {
        var section = Section("parkedVersions");
        var cancellation = TestContext.Current.CancellationToken;
        var first = section["replies"]![0]!;
        var say = first["say"]!.GetValue<string>();
        var question = first["question"]!["text"]!.GetValue<string>();
        Assert.DoesNotContain(question, say, StringComparison.Ordinal);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector([first.DeepClone()]), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);

        var path = Path.Combine(Path.GetTempPath(), $"asked-{Guid.NewGuid():N}.voxclip");
        try
        {
            await File.WriteAllTextAsync(path, ProjectSerialization.Serialize(session.Project), cancellation);
            var loaded = (await new ProjectStore().LoadAsync(path, cancellation)).Project;
            var asked = loaded.AgentThread!.Turns[^1];
            Assert.Contains(question, asked.Summary, StringComparison.Ordinal);
            Assert.Contains(say, asked.Summary, StringComparison.Ordinal);

            var connector = new ScriptedConnector([Done("No music, then.")]);
            var reopened = new AgentChatSession(loaded, FixtureLoader.SharedRoot, connector, "fixture");
            await reopened.SendAsync(new AgentRequest("No", []), cancellation);
            Assert.Contains(question, Assert.Single(connector.Requests).Instruction, StringComparison.Ordinal);
        }
        finally { File.Delete(path); }
    }

    /// <summary>#114 V3: a question is its turn instance, not its ordinal. Undo past it, then a request that reuses the
    /// turn's ID: no question is open and the next message carries none.</summary>
    [Fact]
    public async Task AnUndoneQuestionNeverAttachesToAReusedTurnId()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var basis = Basis();
        var tick = 0;
        var connector = new ScriptedConnector([section["question"]!.DeepClone(), Done("Added a warm bed."), Done("Shorter now.")]);
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, connector, "fixture",
            now: () => DateTimeOffset.FromUnixTimeSeconds(1_800_000_000 + Interlocked.Increment(ref tick)));
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        var asked = session.Project.AgentThread!.Turns[^1];
        Assert.NotNull(session.OpenQuestion);

        session.UpdateProject(basis);
        await session.SendAsync(new AgentRequest("Add a warm music bed.", []), cancellation);
        // r16: #112's session allocates turn IDs itself and never hands one out twice, so the restored project can't make it
        // reuse the asking turn's ID. Either way, no question is open and none attaches.
        var next = session.Project.AgentThread!.Turns[^1];
        Assert.True(next.Id != asked.Id || next.CreatedAt != asked.CreatedAt);
        Assert.Empty(session.OpenQuestions);
        await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.DoesNotContain(connector.Requests.Skip(1), request => request.Instruction.Contains("You asked:", StringComparison.Ordinal));
    }

    /// <summary>#114 XM2, V9: a question quotes back only the steers that didn't go out. Requests the creator queued stay
    /// queued with their attachments and go out in order afterwards, without the question; a new-turn note keeps its aim.</summary>
    [Fact]
    public async Task AQuestionQuotesOnlySteersAndKeepsQueuedRequests()
    {
        var section = Section("steerNotSent");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated([section["reviseQuestion"], Done("Added a warm bed."), Done("Noted.")], 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        var initial = section["initialRequest"]!.GetValue<string>();
        var steer = section["steerRequest"]!.GetValue<string>();
        var queued = section["musicRequest"]!.GetValue<string>();
        const string note = "At 0:01 in the recording: say the client's name.";
        var clip = new AgentContext(AgentContextKind.Clip, ClipId: session.Project.Edits.Clips[^1].Id);
        var moment = AgentAim.Moment(session.Project.Edits.Clips[0].Id, 1);
        var running = session.SendAsync(new AgentRequest(initial, []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest(steer, []), cancellation);
            await session.SendAsync(new AgentRequest(queued, [clip]), cancellation);
            await session.SendAsync(new AgentRequest(note, [], Aim: moment), cancellation, startsNewTurn: true);
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        Assert.Equal([AgentChatSession.NotSentNotice([steer])], notices);
        Assert.Equal(3, connector.Requests.Count);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains("You asked:", StringComparison.Ordinal));
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains(steer, StringComparison.Ordinal));
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal([initial, queued, note], turns.Select(turn => turn.Request.Text));
        Assert.Equal([clip], turns[1].Request.Context);
        Assert.Equal(moment, turns[^1].Request.Aim);
    }

    /// <summary>#114 V5, XW3, r16 (decision 5): Stop while a promoted steer's check runs holds every steer still waiting, in
    /// order, as its saved row behind Run on (#112); an unrelated send waits behind them, and nothing more goes out.</summary>
    [Fact]
    public async Task StopAtAPromotedSteersCheckHoldsEveryWaitingSteer()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated([Done("Tightened the opening."), Done("Added a warm bed.")], 0);
        var held = HeldCheck(gated.Script, call: 2);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture", stepBudget: 1);
        var notices = new QuotedRequests(session);
        var running = session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new AgentRequest("Use the first hook.", []), cancellation);
            await session.SteerAsync(new AgentRequest("Keep the pause after it.", []), cancellation);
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
        Assert.Empty(notices);
        Assert.Equal(["Use the first hook.", "Keep the pause after it."], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.NeedsResume);

        await session.SendAsync(new AgentRequest("Add a warm music bed.", []), cancellation);
        Assert.Equal(["Use the first hook.", "Keep the pause after it.", "Add a warm music bed."], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.Single(held.Connector.Requests);
    }

    /// <summary>#114 XM4, W2, r16 (decisions 1 and 5): Stop during an answer's check holds the answer with its question and
    /// the message queued behind it, as saved rows behind Run on (#112). Nothing is quoted and the question stays open; Run on
    /// sends the answer carrying the question, then the message.</summary>
    [Fact]
    public async Task AStoppedAnswerHoldsItAndTheMessageQueuedBehindIt()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated(new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()).Append(Done("Shorter now.")), 0);
        var held = HeldCheck(gated.Script, call: 2);
        var (session, notices) = await AskAsync(section, held.Connector, gated.Entered, gated.Release);
        var open = Assert.Single(session.OpenQuestions);
        var answer = section["answer"]!.GetValue<string>();
        var answering = session.SendAsync(new AgentRequest(answer, []), cancellation);
        await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
            Assert.NotEmpty(session.QueuedRequests);
            session.Stop();
        }
        finally { held.Release.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        Assert.Equal([answer, "Make it shorter."], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.NeedsResume);
        Assert.Equal(open, Assert.Single(session.OpenQuestions));
        Assert.True(session.IsAnswerWaiting(open.Turn));
        Assert.Single(held.Connector.Requests);

        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(3, held.Connector.Requests.Count);
        var question = section["question"]!["question"]!["text"]!.GetValue<string>();
        Assert.Contains(AgentChatSession.AnswerMessage(question, answer), held.Connector.Requests[1].Instruction, StringComparison.Ordinal);
        Assert.Contains("Make it shorter.", held.Connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("You asked:", held.Connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>#114 V10: a refused revision that then asks a question says why on its turn, as a finished turn does.</summary>
    [Fact]
    public async Task ARefusedRevisionThatAsksSaysWhy()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("reviseIntoPaidVersions");
        var cancellation = TestContext.Current.CancellationToken;
        var revise = section["reviseReplies"]![0]!.DeepClone().AsObject();
        revise["done"] = false;
        revise["question"] = new JsonObject { ["text"] = "Keep the cut instead?", ["answers"] = new JsonArray("Yes", "No") };
        var replies = section["initialReplies"]!.AsArray().Select(item => item!.DeepClone()).Append(revise).ToArray();
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var original = Assert.Single(turn.Changes);
        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, original.Id)),
            cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var refusal = section["expectedRefusal"]!.GetValue<string>();
        Assert.Contains(session.Project.AgentThread!.Turns[^1].Check?.Lines ?? [], line =>
            line.StartsWith("Couldn't make this change:", StringComparison.Ordinal) && line.Contains(refusal, StringComparison.Ordinal));
    }

    /// <summary>#114 V6: every question keeps its own card under its turn; only the latest turn's question is open.</summary>
    [Fact]
    public async Task EveryQuestionKeepsItsOwnCard()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var again = new JsonObject
        {
            ["say"] = "Added it.", ["calls"] = new JsonArray(), ["done"] = false,
            ["question"] = new JsonObject { ["text"] = "Louder?", ["answers"] = new JsonArray("Yes", "No") },
        };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector([section["question"]!.DeepClone(), again]), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        var first = session.Project.AgentThread!.Turns[^1];
        var firstQuestion = session.OpenQuestion!.Question;
        await session.SendAsync(new AgentRequest(section["answer"]!.GetValue<string>(), []), cancellation);
        var second = session.Project.AgentThread!.Turns[^1];
        Assert.NotEqual(first.Id, second.Id);
        Assert.Same(firstQuestion, session.Questions[AgentChatSession.TurnKey.Of(first)]);
        Assert.Equal("Louder?", session.Questions[AgentChatSession.TurnKey.Of(second)].Text);
        Assert.Equal(AgentChatSession.TurnKey.Of(second), session.OpenQuestion?.Turn);
    }

    /// <summary>#114 W5: a card needs the project's copy of its turn to have ended with the question. A restored snapshot
    /// holding the same turn stopped before it asked has no open question, and the next send carries none.</summary>
    [Fact]
    public async Task ARestoredCopyOfTheTurnFromBeforeItAskedHasNoQuestion()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector([section["question"]!.DeepClone(), Done("Added a warm bed.")]);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        Assert.NotNull(session.OpenQuestion);
        var thread = session.Project.AgentThread!;
        var asked = thread.Turns[^1];
        var before = asked with { State = AgentTurnState.Stopped, CompletedAt = null, Summary = "" };
        session.UpdateProject(session.Project with { AgentThread = thread with { Turns = [.. thread.Turns.SkipLast(1), before] } });
        Assert.Equal(AgentChatSession.TurnKey.Of(asked), AgentChatSession.TurnKey.Of(before));
        Assert.Null(session.OpenQuestion);
        Assert.False(AgentChatSession.Ended(before, session.Questions[AgentChatSession.TurnKey.Of(asked)]));

        await session.SendAsync(new AgentRequest("Add a warm music bed.", []), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>Two steers promoted at a turn's end, then a third steered while the first of them ran (#114 W3). The task
    /// is the whole drain.</summary>
    private static async Task<(AgentChatSession Session, QuotedRequests Notices, Task Running)> ThreeSteersAsync(ScriptedConnector connector,
        TaskCompletionSource[] entered, TaskCompletionSource[] release)
    {
        var cancellation = TestContext.Current.CancellationToken;
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        var notices = new QuotedRequests(session);
        var running = session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        try
        {
            await entered[0].Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            await session.SteerAsync(new AgentRequest("S1: use the first hook.", []), cancellation);
            await session.SteerAsync(new AgentRequest("S2: keep the pause.", []), cancellation);
            release[0].TrySetResult();
            await entered[1].Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            Assert.Contains("S1: use the first hook.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
            await session.SteerAsync(new AgentRequest("S3: louder.", []), cancellation);
        }
        finally
        {
            release[0].TrySetResult();
            release[1].TrySetResult();
        }
        return (session, notices, running);
    }

    /// <summary>#114 W3: steers keep the order they were accepted in across promotion waves. With nothing stopped, S2 goes
    /// out before S3.</summary>
    [Fact]
    public async Task SteersFromTwoPromotionWavesGoOutInTheOrderTheyWereAccepted()
    {
        var gated = GatedAt([Done("Tightened."), Done("Used it."), Done("Kept it."), Done("Louder.")], 0, 1);
        var connector = new ScriptedConnector(gated.Script);
        var (_, notices, running) = await ThreeSteersAsync(connector, gated.Entered, gated.Release);
        await running.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal(4, connector.Requests.Count);
        Assert.Contains("S2: keep the pause.", connector.Requests[2].Instruction, StringComparison.Ordinal);
        Assert.Contains("S3: louder.", connector.Requests[3].Instruction, StringComparison.Ordinal);
        Assert.Empty(notices);
    }

    /// <summary>#114 W3, r16 (decision 5): Stop at the next promoted steer's check holds the waiting steers' saved rows behind
    /// Run on (#112), in the order they were accepted.</summary>
    [Fact]
    public async Task StopAfterTwoPromotionWavesHoldsSteersInTheOrderTheyWereAccepted()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var gated = GatedAt([Done("Tightened."), Done("Used it."), Done("Kept it."), Done("Louder.")], 0, 1);
        var held = HeldCheck(gated.Script, call: 3);
        var (session, notices, running) = await ThreeSteersAsync(held.Connector, gated.Entered, gated.Release);
        try
        {
            await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            session.Stop();
        }
        finally { held.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        Assert.Equal(2, held.Connector.Requests.Count);
        Assert.Equal(["S2: keep the pause.", "S3: louder."], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.NeedsResume);
    }

    /// <summary>#114 A1: a finished question turn keeps its question in any review state, such as partial after one of its
    /// rows is undone. A run that stopped or failed has no completion time and has none.</summary>
    [Fact]
    public void AFinishedQuestionTurnKeepsItsQuestionInAnyReviewState()
    {
        var question = new AgentChatSession.Question("Add captions?", ["Yes", "No"]);
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1_800_000_000), new("Cut it.", []), "anthropic",
            "fixture", "Two cuts are on the card. Add captions?", [], AgentTurnState.Pending, [], [], [])
        {
            CompletedAt = DateTimeOffset.FromUnixTimeSeconds(1_800_000_010),
        };
        foreach (var state in new[] { AgentTurnState.Pending, AgentTurnState.Kept, AgentTurnState.Undone, AgentTurnState.Partial })
            Assert.True(AgentChatSession.Ended(turn with { State = state }, question), state.ToString());
        Assert.False(AgentChatSession.Ended(turn with { State = AgentTurnState.Running }, question));
        Assert.False(AgentChatSession.Ended(turn with { State = AgentTurnState.Partial, CompletedAt = null }, question));
    }

    /// <summary>#114 A3: a Resume whose turn is gone by the time its check passes sends nothing. r16 (map): only the resume
    /// is refused (#112's stale resume); a message queued meanwhile isn't quoted, and the queue goes on.</summary>
    [Fact]
    public async Task AResumeWhoseTurnIsGoneSendsNothingAndTheQueueGoesOn()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var replies = new[] { section["question"]!.DeepClone(), working, Done("Opened on the result.") }
            .Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply, model)))).ToArray();
        var held = HeldCheck(replies, call: 3);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, held.Connector, "fixture", stepBudget: 1);
        var notices = new QuotedRequests(session, joined: false);
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), cancellation);
        Assert.NotEmpty(session.OpenQuestions);
        var asked = session.Project;
        await session.SendAsync(new AgentRequest("Make it longer.", []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);

        var resuming = session.ResumeAsync(cancellation);
        await held.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
            session.UpdateProject(asked);
        }
        finally { held.Release.TrySetResult(); }
        await resuming.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.DoesNotContain("Make it shorter.", notices);
        Assert.Empty(session.QueuedRequests);
        Assert.Equal(3, held.Connector.Requests.Count);
        Assert.Contains("Make it shorter.", held.Connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("You asked:", held.Connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>#114 A6: a request whose send is cancelled before its check never goes out later: it is quoted back, nothing
    /// waits, and the next answer, with a fresh token, carries the question.</summary>
    [Fact]
    public async Task ASendCancelledBeforeItsCheckIsQuotedBack()
    {
        var section = Section("answerAfterChange");
        var cancellation = TestContext.Current.CancellationToken;
        var (connector, entered, release) = AskedScript(section);
        var (session, notices) = await AskAsync(section, connector, entered, release);
        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        await session.SendAsync(new AgentRequest("Takeaway first.", []), caller.Token, onAccepted: caller.Cancel);
        Assert.Equal([AgentChatSession.NotSentNotice(["Takeaway first."])], notices);
        Assert.Empty(session.QueuedRequests);

        await session.SendAsync(new AgentRequest("Result", []), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        var question = section["question"]!["question"]!["text"]!.GetValue<string>();
        Assert.Contains(AgentChatSession.AnswerMessage(question, "Result"), connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains("Takeaway first.", StringComparison.Ordinal));
    }

    /// <summary>#114 A6, r16 (decision 2): a send cancelled while its turn runs stops only that turn. Caller cancellation never
    /// holds the queue, so the message queued behind it goes out, and nothing is quoted.</summary>
    [Fact]
    public async Task ASendCancelledWhileItRunsStopsItsTurnAndTheQueuedMessageGoesOut()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated([Done("Tightened."), Done("Shorter now.")], 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var running = session.SendAsync(new AgentRequest("Tighten the opening.", []), caller.Token);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
            caller.Cancel();
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        Assert.Empty(session.QueuedRequests);
        Assert.False(session.NeedsResume);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Make it shorter.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.First(turn => turn.Request.Text == "Tighten the opening.").State);
    }

    /// <summary>#114 C1, r16 (decision 2): the caller's cancellation stops its own turn, so the steer it caught is quoted; the
    /// message queued behind it isn't held and goes out.</summary>
    [Fact]
    public async Task ACancelledSendQuotesItsSteerAndTheQueuedMessageGoesOut()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated([Done("Tightened."), Done("Shorter now.")], 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var running = session.SendAsync(new AgentRequest("Tighten the opening.", []), caller.Token);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
            await session.SteerAsync(new AgentRequest("Keep the joke.", []), cancellation);
            caller.Cancel();
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal([AgentChatSession.NotSentNotice(["Keep the joke."])], notices);
        Assert.Empty(session.QueuedRequests);
        Assert.False(session.NeedsResume);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Make it shorter.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains("Keep the joke.", StringComparison.Ordinal));
    }

    /// <summary>r17 (R13, Q2): the caller's own cancellation of a request still queued takes it out with its saved row and
    /// quotes it once, in the order it was accepted. Nothing is held, and another caller's request behind it still runs.</summary>
    [Fact]
    public async Task CancellingAQueuedRequestsOwnTokenQuotesOnlyItAndTheRequestBehindRuns()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated([Done("Tightened."), Done("Titled.")], 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        var running = session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        using var own = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        try
        {
            await session.SendAsync(new AgentRequest("Make it shorter.", []), own.Token);
            await session.SendAsync(new AgentRequest("Add a title.", []), cancellation);
            var told = new List<string>();
            session.OnChange = () => told.AddRange(session.TakeRefusedRequests().Select(item => item.Request.Text));
            own.Cancel();
            session.OnChange = null;
            // The quote is there before anyone is told.
            Assert.Equal(["Make it shorter."], told);
            Assert.False(session.NeedsResume);
            Assert.Equal(["Add a title."], session.QueuedRequests.Select(queued => queued.Request.Text));
            Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Make it shorter.");
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Add a title.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains("Make it shorter.", StringComparison.Ordinal));
    }

    /// <summary>r17 (R13): one token shared by a running request and the one queued behind it stops the first and quotes the
    /// second, as main did; nothing is held.</summary>
    [Fact]
    public async Task ASharedCallerTokenStopsTheRunningRequestAndQuotesTheQueuedOne()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var gated = Gated([Done("Tightened.")], 0);
        var connector = new ScriptedConnector(gated.Script);
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session, joined: false);
        using var caller = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        var running = session.SendAsync(new AgentRequest("Tighten the opening.", []), caller.Token);
        await gated.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SendAsync(new AgentRequest("Make it shorter.", []), caller.Token);
            caller.Cancel();
        }
        finally { gated.Release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(["Make it shorter."], notices);
        Assert.Equal([AgentChatSession.StoppedBeforeSentReason], notices.Reasons);
        Assert.False(session.NeedsResume);
        Assert.Empty(session.QueuedRequests);
        Assert.Single(connector.Requests);
    }

    /// <summary>#114 C4, I3: an acceptance callback that throws changes nothing: the request goes out once, nothing is quoted
    /// and the next send goes out alone.</summary>
    [Fact]
    public async Task AFailedAcceptanceCallbackDoesNotStopTheSend()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector(Replies(Done("Tightened."), Done("Shorter now.")));
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation,
            onAccepted: () => throw new InvalidOperationException("The callback failed."));
        Assert.Empty(notices);
        Assert.Empty(session.QueuedRequests);
        Assert.Contains("Tighten the opening.", Assert.Single(connector.Requests).Instruction, StringComparison.Ordinal);
        await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Make it shorter.", connector.Requests[1].Instruction, StringComparison.Ordinal);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
    }

    /// <summary>#114 C4, I3: a Resume whose notifications throw goes on as if they hadn't: the turn continues, and the session
    /// is free for the next send.</summary>
    [Fact]
    public async Task AResumeWhoseNotificationsThrowGoesOn()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector(Replies(JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!, Done("Tightened."), Done("Shorter now.")));
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        session.OnChange = () => throw new InvalidOperationException("The notification failed.");
        await session.ResumeAsync(cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        session.OnChange = null;
        await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Empty(session.QueuedRequests);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
    }

    /// <summary>#114 D2, r16 (decision 5: #112's approval model): a decline is committed before anything hears of it. A
    /// notification that throws as the hold ends can't bring the banner back: the declined request's row waits for Run on, a
    /// later send waits behind it without asking again, and Run on sends each once, in order.</summary>
    [Fact]
    public async Task ADeclinedRequestStaysDeclinedWhenTheIdleNotificationThrows()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector(Replies(Done("Tightened."), Done("Shorter now."))) { AuthMethod = "api_key" };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        session.OnChange = () =>
        {
            if (session.Status is AgentChatSession.SessionStatus.Idle) throw new InvalidOperationException("The notification failed.");
        };
        await session.RespondAsync(approval, allow: false, cancellation);
        session.OnChange = null;
        Assert.Equal(["Tighten the opening."], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.NeedsResume);
        await session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
        Assert.IsNotType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        Assert.Equal(["Tighten the opening.", "Make it shorter."], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.Empty(connector.Requests);
        connector.AuthMethod = "plan";
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Tighten the opening.", connector.Requests[0].Instruction, StringComparison.Ordinal);
        Assert.Contains("Make it shorter.", connector.Requests[1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>#114 F2, r16 (decision 5: #112's approval model): an Allow whose first notification starts another request and
    /// throws loses nothing. Allow launches the held request, whose own check runs again (the gated second check); the new
    /// request waits behind it. Nothing is quoted, and A and B each go out once without faulting.</summary>
    [Fact]
    public async Task AnAllowWhoseNotificationStartsARequestLeavesTheQueueToItsDrain()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var (connector, entered, gate) = GatedOnSecondCheck(Done("Tightened."), Done("Shorter now."));
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Task? started = null;
        session.OnChange = () =>
        {
            session.OnChange = null;
            started = session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
            throw new InvalidOperationException("The notification failed.");
        };
        var responding = session.RespondAsync(approval, allow: true, cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        gate.TrySetResult();
        await responding.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await started!.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Tighten the opening.", connector.Requests[0].Instruction, StringComparison.Ordinal);
        Assert.Contains("Make it shorter.", connector.Requests[1].Instruction, StringComparison.Ordinal);
        Assert.Empty(session.QueuedRequests);
    }

    /// <summary>#114 F2, r16 (decision 5: #112's approval model): a decline whose first notification starts another request and
    /// steers loses nothing. Not Now ends the hold and keeps the declined request's row, so the new request and the steer (its
    /// own request, as nothing runs) wait behind it for Run on: nothing is quoted or sent. Run on sends each once, in order.</summary>
    [Fact]
    public async Task ADeclineWhoseNotificationStartsARequestKeepsEveryRequestWaitingForRunOn()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector(Replies(Done("Tightened."), Done("Shorter now."), Done("Kept."))) { AuthMethod = "api_key" };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture");
        var notices = new QuotedRequests(session);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Task? started = null;
        Task? steered = null;
        session.OnChange = () =>
        {
            session.OnChange = null;
            // Signed in without a key now, so nothing needs approval after Run on.
            connector.AuthMethod = "plan";
            started = session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
            steered = session.SteerAsync(new AgentRequest("Keep the joke.", []), cancellation);
        };
        await session.RespondAsync(approval, allow: false, cancellation);
        await started!.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await steered!.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        Assert.Equal(["Tighten the opening.", "Make it shorter.", "Keep the joke."], session.QueuedRequests.Select(item => item.Request.Text));
        Assert.True(session.NeedsResume);
        Assert.Empty(connector.Requests);
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(notices);
        Assert.Empty(session.QueuedRequests);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains("Tighten the opening.", connector.Requests[0].Instruction, StringComparison.Ordinal);
        Assert.Contains("Make it shorter.", connector.Requests[1].Instruction, StringComparison.Ordinal);
        Assert.Contains("Keep the joke.", connector.Requests[2].Instruction, StringComparison.Ordinal);
    }

    public enum Operation { Allow, Decline, Resume }

    public enum Reentry { Send, Resume, Steer, Throw }

    /// <summary>#114 H4, decision 3: an observer that sends, continues, steers or throws inside the first notification of an
    /// Allow, a decline or a Continue. Connector replies complete at once, so the nested work finishes before the
    /// notification returns. Every request is sent, quoted or left waiting exactly as listed: none is lost or quoted twice,
    /// nothing is continued without the creator, and no extra request reaches the connector. r16 (decision 5, #112's approval
    /// model): Allow sends the held request and a nested Continue continues nothing; Not Now keeps the held request waiting
    /// for Run on. A steer nested in Allow (requests -1) joins the released request's first step when it gets there first,
    /// or goes out as its own request after it, as on Mac: one or two requests, and the steer goes out once either way.</summary>
    [Theory]
    [InlineData(Operation.Allow, Reentry.Send, 2, "", false)]
    [InlineData(Operation.Allow, Reentry.Resume, 1, "", false)]
    [InlineData(Operation.Allow, Reentry.Steer, -1, "", false)]
    [InlineData(Operation.Allow, Reentry.Throw, 1, "", false)]
    [InlineData(Operation.Decline, Reentry.Send, 0, "", true)]
    [InlineData(Operation.Decline, Reentry.Resume, 0, "", true)]
    [InlineData(Operation.Decline, Reentry.Steer, 0, "", true)]
    [InlineData(Operation.Decline, Reentry.Throw, 0, "", true)]
    [InlineData(Operation.Resume, Reentry.Send, 3, "", false)]
    [InlineData(Operation.Resume, Reentry.Resume, 2, "", false)]
    [InlineData(Operation.Resume, Reentry.Steer, 2, "", false)]
    [InlineData(Operation.Resume, Reentry.Throw, 2, "", false)]
    public async Task AReentrantNotificationLosesRepeatsAndContinuesNothing(Operation operation, Reentry reentry, int requests, string quoted, bool waiting)
    {
        var cancellation = TestContext.Current.CancellationToken;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var connector = new ScriptedConnector(Replies(working, working, working, working))
        {
            AuthMethod = operation == Operation.Resume ? "plan" : "api_key",
        };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        var notices = new QuotedRequests(session, joined: false);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        var approval = (session.Status as AgentChatSession.SessionStatus.ApprovalRequired)?.Approval;
        Assert.Equal(operation == Operation.Resume, approval is null);
        Task? nested = null;
        var reentered = false;
        session.OnChange = () =>
        {
            // r16: the first notification after the hold ends.
            if (operation != Operation.Resume && session.NeededApproval is not null) return;
            session.OnChange = null;
            reentered = true;
            nested = reentry switch
            {
                Reentry.Send => session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation),
                Reentry.Resume => session.ResumeAsync(cancellation),
                Reentry.Steer => session.SteerAsync(new AgentRequest("Keep the joke.", []), cancellation),
                _ => throw new InvalidOperationException("The notification failed."),
            };
        };
        Task Operate() => operation switch
        {
            Operation.Allow => session.RespondAsync(approval!, allow: true, cancellation),
            Operation.Decline => session.RespondAsync(approval!, allow: false, cancellation),
            _ => session.ResumeAsync(cancellation),
        };
        // An observer that throws changes nothing: the operation goes on as with a quiet observer (#114 I3).
        await Operate();
        Assert.True(reentered, "The observer never reentered.");
        if (nested is not null) await nested.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        if (requests < 0) Assert.InRange(connector.Requests.Count, 1, 2);
        else Assert.Equal(requests, connector.Requests.Count);
        string[] expected = quoted.Length == 0 ? [] : [quoted];
        Assert.Equal(expected, notices);
        Assert.Equal(waiting, session.QueuedRequests.Count > 0);
        // Whatever the observer started is sent, quoted or waiting, and never sent twice.
        var started = reentry switch { Reentry.Send => "Make it shorter.", Reentry.Steer => "Keep the joke.", _ => null };
        if (started is not null)
        {
            var sent = connector.Requests.Count(request => request.Instruction.Contains(started, StringComparison.Ordinal));
            Assert.True(sent == 1 || waiting, $"“{started}” went out {sent} times.");
        }
    }

    /// <summary>#114 H4: an Allow whose Idle notification sends another request, which completes at once and ends at its step
    /// budget, leaves that new suspension alone. Nothing is continued until the creator says so.</summary>
    [Fact]
    public async Task AnAllowLeavesASuspensionItsNotificationMadeForTheCreator()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var connector = new ScriptedConnector(Replies(Done("Tightened."), working, working)) { AuthMethod = "api_key" };
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Task? started = null;
        session.OnChange = () =>
        {
            session.OnChange = null;
            started = session.SendAsync(new AgentRequest("Make it shorter.", []), cancellation);
        };
        await session.RespondAsync(approval, allow: true, cancellation);
        await started!.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        await session.ResumeAsync(cancellation);
        Assert.Equal(3, connector.Requests.Count);
    }

    /// <summary>#114 H4: an Allow for a paused turn whose first notification continues that turn and then throws keeps the
    /// new pause, so Continue still works. r16 (decision 5): Allow itself resumes a turn stopped for approval (#112), so the
    /// nested Continue continues nothing.</summary>
    [Fact]
    public async Task AnAllowWhoseNotificationContinuesAndThrowsKeepsTheNewPause()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var connector = new ScriptedConnector(Replies(working, working, working));
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        connector.AuthMethod = "api_key";
        await session.ResumeAsync(cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Task? continued = null;
        session.OnChange = () =>
        {
            if (session.NeededApproval is not null) return;
            session.OnChange = null;
            continued = session.ResumeAsync(cancellation);
            throw new InvalidOperationException("The notification failed.");
        };
        await session.RespondAsync(approval, allow: true, cancellation);
        await continued!.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        await session.ResumeAsync(cancellation);
        Assert.Equal(3, connector.Requests.Count);
    }

    /// <summary>#114 I2: a blocked check leaves the pause to the creator: nothing more is sent, and Continue still works.
    /// r16 (decision 5): Allow itself resumes the turn stopped for approval (#112), so the nested Continue in its first
    /// notification adds nothing; the resumed turn's own check finds the connector offline.</summary>
    [Fact]
    public async Task AnAllowWhoseNotificationContinuesIntoABlockedCheckLeavesThatPause()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var connector = new ScriptedConnector(Replies(working, working, working));
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        await session.SendAsync(new AgentRequest("Tighten the opening.", []), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        connector.AuthMethod = "api_key";
        await session.ResumeAsync(cancellation);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Task? continued = null;
        session.OnChange = () =>
        {
            if (session.NeededApproval is not null) return;
            session.OnChange = null;
            continued = session.ResumeAsync(cancellation);
        };
        connector.Status = new ConnectorStatus.Unavailable("The connector is offline.");
        await session.RespondAsync(approval, allow: true, cancellation);
        await continued!.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await session.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Single(connector.Requests);
        Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(session.Status);
        connector.Status = new ConnectorStatus.Ready();
        await session.ResumeAsync(cancellation);
        Assert.Equal(2, connector.Requests.Count);
    }

    /// <summary>A key connector whose second status check waits for the gate.</summary>
    private static (ScriptedConnector Connector, TaskCompletionSource Entered, TaskCompletionSource Gate) GatedOnSecondCheck(params JsonNode[] replies)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(Replies(replies))
        {
            AuthMethod = "api_key",
            StatusProbe = async (count, token) =>
            {
                if (count == 2)
                {
                    entered.TrySetResult();
                    await gate.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        return (connector, entered, gate);
    }

    private static ScriptedConnector.Reply[] Replies(params JsonNode[] replies) =>
        [.. replies.Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply, model))))];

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

    private static Project PlaceVoiceTake(Project basis, JsonNode takeNode)
    {
        var asset = JsonSerializer.Deserialize(takeNode["asset"]!.ToJsonString(), ProjectJsonContext.Default.VoiceLabAsset)!;
        var segment = JsonSerializer.Deserialize(takeNode["segment"]!.ToJsonString(), ProjectJsonContext.Default.VoiceLabSegment)!;
        var existingAssets = basis.VoiceLab.Assets ?? [];
        var assets = existingAssets.Any(item => item.Id == asset.Id) ? existingAssets : [.. existingAssets, asset];
        var segments = basis.VoiceLab.Segments.Where(item => item.Id != segment.Id).Append(segment).ToArray();
        return basis with { VoiceLab = basis.VoiceLab with { Assets = assets, Segments = segments } };
    }

    private static Project PlaceMusicTrack(Project basis, JsonNode trackNode)
    {
        var track = JsonSerializer.Deserialize(trackNode.ToJsonString(), ProjectJsonContext.Default.ProjectMusic)!;
        return basis with { Music = [.. basis.Music.Where(item => item.ClipId != track.ClipId), track] };
    }

    private static AgentOffers.Receipt ReadReceipt(JsonNode node) =>
        new(node["assetId"]!.GetValue<string>(), decimal.Parse(node["usd"]!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture));

    /// <summary>#129 §5.3 paidVoiceLifecycle: quote two paid voice versions, refuse preview/choose/keep before bind (even after receipt),
    /// bind B via AlternateBasis + BindAlternateByOffer, preview B, choose B (declines A), round-trip v10, and undo cleanly.</summary>
    [Fact]
    public async Task PaidVoiceLifecycle()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("paidVoiceLifecycle");
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        Assert.Equal(10, saved.SchemaVersion);
        var turn = Assert.Single(saved.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.Equal(AgentReviewState.NeedsYou, turn.ReviewState(change));
        Assert.Equal("A", change.ChosenAlternate);
        Assert.Empty(change.Patch);
        Assert.Equal(section["expectedLabels"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray(),
            change.Alternates!.Select(alt => alt.Label).ToArray());
        Assert.All(change.Alternates!, alt => { Assert.NotNull(alt.OfferId); Assert.Empty(alt.Patch); Assert.False(alt.HasBoundPatch); });
        Assert.Equal(2, turn.Offers.Count);
        Assert.All(turn.Offers, offer =>
        {
            Assert.Equal(AgentOfferKind.Revoice, offer.Kind);
            Assert.Equal(AgentOfferState.Offered, offer.State);
            Assert.True(decimal.Parse(offer.QuoteUSD, System.Globalization.CultureInfo.InvariantCulture) >= 0.05m);
        });

        // Invariant 3: unbought versions cannot be previewed, chosen, or kept.
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.PreviewAlternate(saved, turn.Id, change.Id, "A")).Error);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.PreviewAlternate(saved, turn.Id, change.Id, "B")).Error);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.ChooseAlternate(saved, turn.Id, change.Id, "B")).Error);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.Keep(saved, turn.Id)).Error);

        // Receipt alone (without bound patch) STILL refuses preview, choose, and keep (Invariant 3).
        var offerB = turn.Offers.Single(item => item.Id == change.Alternates![1].OfferId);
        var boughtB = AgentOffers.RecordPurchase(saved, offerB, ReadReceipt(section["receiptB"]!), DateTimeOffset.UnixEpoch);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.PreviewAlternate(boughtB, turn.Id, change.Id, "B")).Error);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.ChooseAlternate(boughtB, turn.Id, change.Id, "B")).Error);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.Keep(boughtB, turn.Id)).Error);

        // Bind B on its own basis.
        var basisB = AgentTurns.AlternateBasis(boughtB, offerB.Id);
        Assert.Equal(turn.Id, basisB.TurnId);
        Assert.Equal(change.Id, basisB.ChangeId);
        Assert.Equal("B", basisB.AlternateId);
        Assert.Empty(basisB.Basis.VoiceLab.Segments);

        var placedB = PlaceVoiceTake(basisB.Basis, section["placedTakeB"]!);
        var boundB = AgentTurns.BindAlternateByOffer(boughtB, basisB.Basis, placedB, offerB.Id);
        var boundRow = boundB.AgentThread!.Turns[0].Changes[0];
        Assert.Empty(boundRow.Patch);
        Assert.Empty(boundB.VoiceLab.Segments);
        Assert.Contains(boundB.VoiceLab.Assets ?? [], asset => asset.Id == "asset-alt-b");
        Assert.False(boundRow.Alternates![0].HasBoundPatch);
        Assert.True(boundRow.Alternates[1].HasBoundPatch);

        // Preview B shows vl-alt-b without mutating saved project.
        var previewB = AgentTurns.PreviewAlternate(boundB, turn.Id, change.Id, "B");
        Assert.Equal(["vl-alt-b"], previewB.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
        Assert.Empty(boundB.VoiceLab.Segments);

        // Choose B applies B, withdraws A's offer, keeps B's bought offer, and round-trips v10.
        var keptB = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(AgentTurns.ChooseAlternate(boundB, turn.Id, change.Id, "B")));
        Assert.Equal(["vl-alt-b"], keptB.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
        var keptTurn = keptB.AgentThread!.Turns[0];
        var keptRow = Assert.Single(keptTurn.Changes);
        Assert.Equal(AgentReviewState.Kept, keptTurn.ReviewState(keptRow));
        Assert.Null(keptRow.Alternates);
        Assert.Equal(AgentOfferState.Declined, keptTurn.Offers.Single(o => o.Id == change.Alternates![0].OfferId).State);
        Assert.Equal(AgentOfferState.Bought, keptTurn.Offers.Single(o => o.Id == offerB.Id).State);

        // Undo removes vl-alt-b cleanly.
        var undoPlan = AgentTurns.PlanUndo(keptB, turn.Id, keptRow.Id);
        Assert.False(undoPlan.RequiresConfirmation);
        var undone = AgentTurns.Undo(keptB, undoPlan);
        Assert.Empty(undone.VoiceLab.Segments);
    }

    /// <summary>#129 §5.3 paidVoiceABSameSlot: buy and bind A (goes live), then buy and bind B on clean basis without A's segment;
    /// pool merge keeps both assets, B.patch never mentions A, Preview/Choose switch cleanly without declining A's bought offer.</summary>
    [Fact]
    public async Task PaidVoiceABSameSlot()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("paidVoiceABSameSlot");
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var live = session.Project;
        var turn = live.AgentThread!.Turns[0];
        var change = turn.Changes[0];
        var offerA = turn.Offers.Single(item => item.Id == change.Alternates![0].OfferId);
        var offerB = turn.Offers.Single(item => item.Id == change.Alternates![1].OfferId);

        // Buy & bind A (currently chosenAlternate -> goes live immediately).
        live = AgentOffers.RecordPurchase(live, offerA, ReadReceipt(section["receiptA"]!), DateTimeOffset.UnixEpoch);
        var basisA = AgentTurns.AlternateBasis(live, offerA.Id);
        var placedA = PlaceVoiceTake(basisA.Basis, section["placedTakeA"]!);
        live = AgentTurns.BindAlternateByOffer(live, basisA.Basis, placedA, offerA.Id);
        Assert.Equal(["vl-alt-a"], live.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
        Assert.NotEmpty(live.AgentThread!.Turns[0].Changes[0].Patch);

        // Invariant 2: AlternateBasis for B must NOT contain A's segment.
        live = AgentOffers.RecordPurchase(live, offerB, ReadReceipt(section["receiptB"]!), DateTimeOffset.UnixEpoch.AddSeconds(1));
        var basisB = AgentTurns.AlternateBasis(live, offerB.Id);
        Assert.Empty(basisB.Basis.VoiceLab.Segments);

        var placedB = PlaceVoiceTake(basisB.Basis, section["placedTakeB"]!);
        live = AgentTurns.BindAlternateByOffer(live, basisB.Basis, placedB, offerB.Id);
        // Live stays on A, while both assets are present in VoiceLab pool and B's patch never mentions A.
        Assert.Equal(["vl-alt-a"], live.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
        var assetIds = (live.VoiceLab.Assets ?? []).Select(asset => asset.Id).ToHashSet(StringComparer.Ordinal);
        Assert.Contains("asset-alt-a", assetIds);
        Assert.Contains("asset-alt-b", assetIds);
        var altB = live.AgentThread!.Turns[0].Changes[0].Alternates![1];
        Assert.NotEmpty(altB.Patch);
        Assert.DoesNotContain(altB.Patch, p => p.Path.Contains("vl-alt-a", StringComparison.Ordinal));

        // Preview B swaps cleanly to vl-alt-b only.
        var previewB = AgentTurns.PreviewAlternate(live, turn.Id, change.Id, "B");
        Assert.Equal(["vl-alt-b"], previewB.VoiceLab.Segments.Select(seg => seg.Id).ToArray());

        // Choose B switches live to vl-alt-b and keeps BOTH bought offers + total spend.
        var keptB = AgentTurns.ChooseAlternate(live, turn.Id, change.Id, "B");
        Assert.Equal(["vl-alt-b"], keptB.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
        var keptOffers = keptB.AgentThread!.Turns[0].Offers;
        Assert.Equal(AgentOfferState.Bought, keptOffers.Single(o => o.Id == offerA.Id).State);
        Assert.Equal(AgentOfferState.Bought, keptOffers.Single(o => o.Id == offerB.Id).State);
        Assert.Equal(0.12m, AgentOffers.Spent(keptB));

        var undone = AgentTurns.Undo(keptB, AgentTurns.PlanUndo(keptB, turn.Id, change.Id));
        Assert.Empty(undone.VoiceLab.Segments);
    }

    /// <summary>#129 §5.3 paidVoiceCrossClipEditDuringGen: a concurrent non-overlapping edit on another clip while B generates
    /// never leaks into B's patch and survives both Choose B and Undo.</summary>
    [Fact]
    public async Task PaidVoiceCrossClipEditDuringGen()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("paidVoiceCrossClipEditDuringGen");
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var initial = session.Project;
        var turn = initial.AgentThread!.Turns[0];
        var change = turn.Changes[0];
        var offerB = turn.Offers.Single(item => item.Id == change.Alternates![1].OfferId);
        var basisB = AgentTurns.AlternateBasis(initial, offerB.Id);
        var placedB = PlaceVoiceTake(basisB.Basis, section["placedTakeB"]!);

        // Concurrent non-overlapping edit lands on another clip before B finishes.
        var otherCut = section["otherCutWordId"]!.GetValue<string>();
        var editedLive = initial with { Edits = initial.Edits with { CutWordIds = [.. initial.Edits.CutWordIds, otherCut] } };
        editedLive = AgentOffers.RecordPurchase(editedLive, offerB, ReadReceipt(section["receiptB"]!), DateTimeOffset.UnixEpoch);

        var bound = AgentTurns.BindAlternateByOffer(editedLive, basisB.Basis, placedB, offerB.Id);
        var altB = bound.AgentThread!.Turns[0].Changes[0].Alternates![1];
        Assert.DoesNotContain(altB.Patch, p => p.Path.Contains("cutWordIds", StringComparison.Ordinal));
        Assert.Contains(otherCut, bound.Edits.CutWordIds);

        var previewB = AgentTurns.PreviewAlternate(bound, turn.Id, change.Id, "B");
        Assert.Equal(["vl-alt-b"], previewB.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
        Assert.Contains(otherCut, previewB.Edits.CutWordIds);

        var keptB = AgentTurns.ChooseAlternate(bound, turn.Id, change.Id, "B");
        Assert.Equal(["vl-alt-b"], keptB.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
        Assert.Contains(otherCut, keptB.Edits.CutWordIds);

        var undone = AgentTurns.Undo(keptB, AgentTurns.PlanUndo(keptB, turn.Id, change.Id));
        Assert.Empty(undone.VoiceLab.Segments);
        Assert.Contains(otherCut, undone.Edits.CutWordIds);
    }

    /// <summary>#129 §5.3 paidMusicLifecycle: library A + generated bed B (with quote & musicShape), bind B on clean basis without A,
    /// preview B, choose B, and reject cross-domain patches.</summary>
    [Fact]
    public async Task PaidMusicLifecycle()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("paidMusicLifecycle");
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var turn = Assert.Single(saved.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.Equal("A", change.ChosenAlternate);
        Assert.Equal("Warm acoustic", MusicProject.Entry("clip-main", saved)?.Title);
        Assert.True(change.Alternates![0].HasBoundPatch);
        Assert.False(change.Alternates[1].HasBoundPatch);

        var offerB = Assert.Single(turn.Offers);
        Assert.Equal(AgentOfferKind.GenerateMusic, offerB.Kind);
        Assert.Equal(section["expectedQuoteUSD"]!.GetValue<string>(), offerB.QuoteUSD);
        Assert.Equal(section["expectedDuckDb"]!.GetValue<double>(), offerB.MusicShape?.DuckDb);

        // Receipt alone refuses preview/choose on B.
        var boughtB = AgentOffers.RecordPurchase(saved, offerB, ReadReceipt(section["receiptB"]!), DateTimeOffset.UnixEpoch);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.PreviewAlternate(boughtB, turn.Id, change.Id, "B")).Error);
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.ChooseAlternate(boughtB, turn.Id, change.Id, "B")).Error);

        // Invariant 2 & 5: basisB has no Warm acoustic track on clip-main.
        var basisB = AgentTurns.AlternateBasis(boughtB, offerB.Id);
        Assert.Null(MusicProject.Entry("clip-main", basisB.Basis));

        // Cross-clip music patch is refused by BindAlternateByOffer.
        var wrongClipTrack = section["placedTrackB"]!.DeepClone().AsObject();
        wrongClipTrack["clipId"] = "clip-other";
        var wrongClipPlaced = PlaceMusicTrack(basisB.Basis, wrongClipTrack);
        Assert.Equal(AgentTurnError.InvalidPatch,
            Assert.Throws<AgentTurnException>(() => AgentTurns.BindAlternateByOffer(boughtB, basisB.Basis, wrongClipPlaced, offerB.Id)).Error);

        // Valid music track binds cleanly.
        var placedB = PlaceMusicTrack(basisB.Basis, section["placedTrackB"]!);
        var boundB = AgentTurns.BindAlternateByOffer(boughtB, basisB.Basis, placedB, offerB.Id);
        Assert.Equal("Warm acoustic", MusicProject.Entry("clip-main", boundB)?.Title);
        var previewB = AgentTurns.PreviewAlternate(boundB, turn.Id, change.Id, "B");
        Assert.Equal("gen-piano", MusicProject.Entry("clip-main", previewB)?.Id);
        Assert.Equal(-12, MusicProject.Entry("clip-main", previewB)?.DuckDb);

        var keptB = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(AgentTurns.ChooseAlternate(boundB, turn.Id, change.Id, "B")));
        Assert.Equal("gen-piano", MusicProject.Entry("clip-main", keptB)?.Id);
        Assert.Null(keptB.AgentThread!.Turns[0].Changes[0].Alternates);

        var undone = AgentTurns.Undo(keptB, AgentTurns.PlanUndo(keptB, turn.Id, change.Id));
        Assert.Null(MusicProject.Entry("clip-main", undone));
    }

    /// <summary>#129 §5.3 paidMusicABSameSlot: two generated music beds on one clip; buy & bind A, then buy & bind B on clean basis.</summary>
    [Fact]
    public async Task PaidMusicABSameSlot()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("paidMusicABSameSlot");
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var live = session.Project;
        var turn = Assert.Single(live.AgentThread!.Turns);
        var change = Assert.Single(turn.Changes);
        Assert.Empty(change.Patch);
        var offerA = turn.Offers.Single(o => o.Id == change.Alternates![0].OfferId);
        var offerB = turn.Offers.Single(o => o.Id == change.Alternates![1].OfferId);
        Assert.Equal(-12, offerA.MusicShape?.DuckDb);
        Assert.Equal(-15, offerB.MusicShape?.DuckDb);

        // Buy & bind A (goes live immediately).
        live = AgentOffers.RecordPurchase(live, offerA, ReadReceipt(section["receiptA"]!), DateTimeOffset.UnixEpoch);
        var basisA = AgentTurns.AlternateBasis(live, offerA.Id);
        live = AgentTurns.BindAlternateByOffer(live, basisA.Basis, PlaceMusicTrack(basisA.Basis, section["placedTrackA"]!), offerA.Id);
        Assert.Equal("gen-piano", MusicProject.Entry("clip-main", live)?.Id);

        // Buy & bind B on clean basis without A.
        live = AgentOffers.RecordPurchase(live, offerB, ReadReceipt(section["receiptB"]!), DateTimeOffset.UnixEpoch.AddSeconds(1));
        var basisB = AgentTurns.AlternateBasis(live, offerB.Id);
        Assert.Null(MusicProject.Entry("clip-main", basisB.Basis));
        live = AgentTurns.BindAlternateByOffer(live, basisB.Basis, PlaceMusicTrack(basisB.Basis, section["placedTrackB"]!), offerB.Id);
        Assert.Equal("gen-piano", MusicProject.Entry("clip-main", live)?.Id);

        var previewB = AgentTurns.PreviewAlternate(live, turn.Id, change.Id, "B");
        Assert.Equal("gen-strings", MusicProject.Entry("clip-main", previewB)?.Id);

        var keptB = AgentTurns.ChooseAlternate(live, turn.Id, change.Id, "B");
        Assert.Equal("gen-strings", MusicProject.Entry("clip-main", keptB)?.Id);
        Assert.Equal(AgentOfferState.Bought, keptB.AgentThread!.Turns[0].Offers.Single(o => o.Id == offerA.Id).State);
        Assert.Equal(AgentOfferState.Bought, keptB.AgentThread!.Turns[0].Offers.Single(o => o.Id == offerB.Id).State);
    }

    /// <summary>#129 §5.3 revisePaidItemRule: Invariant 1 refuses off-target paid revisions with outsideAim and accepts on-target ones.</summary>
    [Fact]
    public async Task RevisePaidItemRule()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("revisePaidItemRule");
        var expectedRefusal = section["expectedRefusal"]!.GetValue<string>();
        var ct = TestContext.Current.CancellationToken;

        // 1. Cut w8 -> revise into voice rewrites on w1..w3: refused.
        {
            var sub = section["cutOtherWordsRefused"]!;
            var replies = sub["initialReplies"]!.AsArray().Concat(sub["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
            var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
            await session.SendAsync(new AgentRequest(sub["initialRequest"]!.GetValue<string>(), []), ct);
            var turn = session.Project.AgentThread!.Turns[0];
            var orig = turn.Changes[0];
            await session.SendAsync(new AgentRequest(sub["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, orig.Id)), ct);
            Assert.Equal(sub["expectedCutWordIds"]!.AsArray().Select(item => item!.GetValue<string>()).ToArray(), session.Project.Edits.CutWordIds);
            Assert.Empty(session.Project.AgentThread!.Turns[0].Offers);
            Assert.Contains(session.Project.AgentThread!.Turns[^1].Steps, step => !step.Ok && step.Digest.Contains(expectedRefusal, StringComparison.Ordinal));
        }

        // 2. Music row -> revise into voice rewrites: refused.
        {
            var sub = section["musicToVoiceRefused"]!;
            var replies = sub["initialReplies"]!.AsArray().Concat(sub["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
            var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
            await session.SendAsync(new AgentRequest(sub["initialRequest"]!.GetValue<string>(), []), ct);
            var turn = session.Project.AgentThread!.Turns[0];
            var orig = turn.Changes[0];
            await session.SendAsync(new AgentRequest(sub["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, orig.Id)), ct);
            Assert.Equal("Warm acoustic", MusicProject.Entry("clip-main", session.Project)?.Title);
            Assert.Empty(session.Project.AgentThread!.Turns[0].Offers);
            Assert.Contains(session.Project.AgentThread!.Turns[^1].Steps, step => !step.Ok && step.Digest.Contains(expectedRefusal, StringComparison.Ordinal));
        }

        // 3. Cut w1..w3 -> revise into voice rewrites on w1..w3: accepted.
        {
            var sub = section["cutToVoiceAccepted"]!;
            var replies = sub["initialReplies"]!.AsArray().Concat(sub["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
            var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
            await session.SendAsync(new AgentRequest(sub["initialRequest"]!.GetValue<string>(), []), ct);
            var turn = session.Project.AgentThread!.Turns[0];
            var orig = turn.Changes[0];
            await session.SendAsync(new AgentRequest(sub["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, orig.Id)), ct);
            var revisedTurn = session.Project.AgentThread!.Turns[0];
            var revised = Assert.Single(revisedTurn.Changes);
            Assert.Equal(sub["expectedVersion"]!.GetValue<int>(), revised.ReviewVersion);
            Assert.Empty(session.Project.Edits.CutWordIds);
            Assert.Equal(2, revised.Alternates?.Count);
            Assert.Equal(2, revisedTurn.Offers.Count);
            Assert.All(revisedTurn.Offers, offer => Assert.Equal(AgentOfferKind.Revoice, offer.Kind));
        }

        // 4. Music row -> revise into two generated music beds on clip-main: accepted.
        {
            var sub = section["musicToPaidBedsAccepted"]!;
            var replies = sub["initialReplies"]!.AsArray().Concat(sub["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
            var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
            await session.SendAsync(new AgentRequest(sub["initialRequest"]!.GetValue<string>(), []), ct);
            var turn = session.Project.AgentThread!.Turns[0];
            var orig = turn.Changes[0];
            await session.SendAsync(new AgentRequest(sub["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, orig.Id)), ct);
            var revisedTurn = session.Project.AgentThread!.Turns[0];
            var revised = Assert.Single(revisedTurn.Changes);
            Assert.Equal(sub["expectedVersion"]!.GetValue<int>(), revised.ReviewVersion);
            Assert.Null(MusicProject.Entry("clip-main", session.Project));
            Assert.Equal(2, revised.Alternates?.Count);
            Assert.Equal(2, revisedTurn.Offers.Count);
            Assert.All(revisedTurn.Offers, offer => Assert.Equal(AgentOfferKind.GenerateMusic, offer.Kind));
        }
    }

    /// <summary>#129 §5.3 reviseReusingLettersAndLateBind: revising paid A/B reuses letters A/B with unique offer IDs, declines old
    /// offers, refuses late bind on old offer ID with WithdrawnTake (while keeping its receipt/spend), and binds new B cleanly.</summary>
    [Fact]
    public async Task ReviseReusingLettersAndLateBind()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("reviseReusingLettersAndLateBind");
        var ct = TestContext.Current.CancellationToken;
        var replies = section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray();
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new AgentRequest(section["initialRequest"]!.GetValue<string>(), []), ct);

        var initialProject = session.Project;
        var turn = initialProject.AgentThread!.Turns[0];
        var origRow = turn.Changes[0];
        var oldOfferAId = origRow.Alternates![0].OfferId!;
        var oldOfferB = turn.Offers.Single(item => item.Id == origRow.Alternates[1].OfferId);
        var oldBasisB = AgentTurns.AlternateBasis(initialProject, oldOfferB.Id);
        var oldPlacedB = PlaceVoiceTake(oldBasisB.Basis, section["oldTakeB"]!);

        // Revise row into two new paid versions reusing letters A and B.
        await session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, origRow.Id)), ct);
        var afterRevise = session.Project;
        var revisedTurn = afterRevise.AgentThread!.Turns[0];
        var revisedRow = Assert.Single(revisedTurn.Changes);
        Assert.Equal(["A", "B"], revisedRow.Alternates!.Select(alt => alt.Id).ToArray());
        var newOfferAId = revisedRow.Alternates![0].OfferId!;
        var newOfferBId = revisedRow.Alternates![1].OfferId!;
        Assert.NotEqual(oldOfferAId, newOfferAId);
        Assert.NotEqual(oldOfferB.Id, newOfferBId);
        Assert.Equal(AgentOfferState.Declined, revisedTurn.Offers.Single(o => o.Id == oldOfferAId).State);
        Assert.Equal(AgentOfferState.Declined, revisedTurn.Offers.Single(o => o.Id == oldOfferB.Id).State);

        // Late purchase settles for oldOfferB -> receipt & spend are preserved, but BindAlternateByOffer throws WithdrawnTake.
        var lateSettled = AgentOffers.RecordPurchase(afterRevise, oldOfferB, ReadReceipt(section["oldReceiptB"]!), DateTimeOffset.UnixEpoch);
        Assert.Equal(AgentOfferState.Bought, lateSettled.AgentThread!.Turns[0].Offers.Single(o => o.Id == oldOfferB.Id).State);
        Assert.Equal(0.04m, AgentOffers.Spent(lateSettled));
        var error = Assert.Throws<AgentTurnException>(() => AgentTurns.BindAlternateByOffer(lateSettled, oldBasisB.Basis, oldPlacedB, oldOfferB.Id));
        Assert.Equal(AgentTurnError.Unavailable, error.Error);
        Assert.Equal(AgentTurns.WithdrawnTake, error.Message);

        // New B is still completely untouched and can be bought & bound by newOfferBId.
        Assert.False(lateSettled.AgentThread.Turns[0].Changes[0].Alternates![1].HasBoundPatch);
        var newOfferB = lateSettled.AgentThread.Turns[0].Offers.Single(o => o.Id == newOfferBId);
        var boughtNewB = AgentOffers.RecordPurchase(lateSettled, newOfferB, ReadReceipt(section["newReceiptB"]!), DateTimeOffset.UnixEpoch.AddSeconds(1));
        var newBasisB = AgentTurns.AlternateBasis(boughtNewB, newOfferBId);
        var boundNewB = AgentTurns.BindAlternateByOffer(boughtNewB, newBasisB.Basis, PlaceVoiceTake(newBasisB.Basis, section["newTakeB"]!), newOfferBId);
        Assert.True(boundNewB.AgentThread!.Turns[0].Changes[0].Alternates![1].HasBoundPatch);
        var keptNewB = AgentTurns.ChooseAlternate(boundNewB, turn.Id, revisedRow.Id, "B");
        Assert.Equal(["vl-new-b"], keptNewB.VoiceLab.Segments.Select(seg => seg.Id).ToArray());
    }

    /// <summary>#129 §5.3 claudeModePaidVersions: in Claude mode, free ALWAYS beats paid regardless of position, and all-paid
    /// stays NeedsYou + Pending (never auto-bought, never Kept).</summary>
    [Fact]
    public async Task ClaudeModePaidVersions()
    {
        using var paidVersions = new PaidVersionsScope(true);
        var section = Section("claudeModePaidVersions");
        var ct = TestContext.Current.CancellationToken;

        // 1. Free A + Paid B -> picks A and keeps it; B stays under Done.
        {
            var sub = section["freeAAndPaidB"]!;
            var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(sub["replies"]!.AsArray()), "fixture", defaultMode: AgentMode.Claude);
            await session.SendAsync(new AgentRequest(sub["request"]!.GetValue<string>(), []), ct);
            var turn = Assert.Single(session.Project.AgentThread!.Turns);
            var change = Assert.Single(turn.Changes);
            Assert.Equal(AgentTurnState.Kept, turn.State);
            Assert.Equal(AgentReviewState.Kept, turn.ReviewState(change));
            Assert.Equal(sub["chosen"]!.GetValue<string>(), change.ChosenAlternate);
            Assert.Equal(sub["expectedTitle"]!.GetValue<string>(), MusicProject.Entry("clip-main", session.Project)?.Title);
            Assert.Equal(1, change.OtherVersionCount);
            Assert.NotNull(change.Alternates![1].OfferId);
            Assert.Empty(change.Alternates[1].Patch);
        }

        // 2. Paid A + Free B -> picks B (free beats paid even in second position) and keeps it.
        {
            var sub = section["paidAAndFreeB"]!;
            var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(sub["replies"]!.AsArray()), "fixture", defaultMode: AgentMode.Claude);
            await session.SendAsync(new AgentRequest(sub["request"]!.GetValue<string>(), []), ct);
            var turn = Assert.Single(session.Project.AgentThread!.Turns);
            var change = Assert.Single(turn.Changes);
            Assert.Equal(AgentTurnState.Kept, turn.State);
            Assert.Equal(AgentReviewState.Kept, turn.ReviewState(change));
            Assert.Equal(sub["chosen"]!.GetValue<string>(), change.ChosenAlternate);
            Assert.Equal(sub["expectedTitle"]!.GetValue<string>(), MusicProject.Entry("clip-main", session.Project)?.Title);
            Assert.Equal(1, change.OtherVersionCount);
        }

        // 3. Paid A + Paid B -> NEVER auto-kept; stays Pending + NeedsYou with empty patch and zero bought offers.
        {
            var sub = section["paidAAndPaidB"]!;
            var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot, new ScriptedConnector(sub["replies"]!.AsArray()), "fixture", defaultMode: AgentMode.Claude);
            await session.SendAsync(new AgentRequest(sub["request"]!.GetValue<string>(), []), ct);
            var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
            var turn = Assert.Single(saved.AgentThread!.Turns);
            var change = Assert.Single(turn.Changes);
            Assert.Equal(AgentTurnState.Pending, turn.State);
            Assert.NotEqual(true, turn.WasKept);
            Assert.Equal(AgentReviewState.NeedsYou, turn.ReviewState(change));
            Assert.Equal(sub["chosen"]!.GetValue<string>(), change.ChosenAlternate);
            Assert.Empty(change.Patch);
            Assert.Empty(saved.VoiceLab.Segments);
            Assert.All(turn.Offers, offer => Assert.Equal(AgentOfferState.Offered, offer.State));
            Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.Keep(saved, turn.Id)).Error);
        }
    }
}

/// <summary>#114's single-question and single-run names, read through r16's per-scope questions and parallel runs (#112).
/// Each test that uses them asks one question at a time and runs one turn.</summary>
internal static class SingleRunNames
{
    extension(AgentChatSession session)
    {
        public AgentChatSession.AskedQuestion? OpenQuestion =>
            session.OpenQuestions.FirstOrDefault() is { } open ? new(open.Turn, open.Question) : null;
        public string? LiveTurnId => session.RunningTurnIds.FirstOrDefault();
        public AgentAim? WorkingAim => session.WorkingAims.FirstOrDefault();
    }
}
