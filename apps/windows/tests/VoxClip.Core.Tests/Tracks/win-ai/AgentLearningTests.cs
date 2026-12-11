using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>Learnings (#113): the shared vectors in shared/fixtures/learnings and the agent-chat learnings replays.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentLearningTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;
    private static JsonNode Fixture(string path) => JsonNode.Parse(FixtureLoader.ReadText(path))!;
    private static Project ReadProject(string path) => ProjectSerialization.Deserialize(FixtureLoader.ReadText(path));
    private static string Temporary() => Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());

    [Fact]
    public void ValidatesLearnOffersFromTheSharedVectors()
    {
        var vectors = Fixture("fixtures/learnings/cases.json");
        Assert.Equal(AgentLearning.MaxRuleCharacters, vectors["maxRuleCharacters"]!.GetValue<int>());
        Assert.Equal(AgentLearning.MaxEvidence, vectors["maxEvidence"]!.GetValue<int>());
        var sentence = vectors["sentence"]!;
        Assert.Equal(AgentLearning.Terminators, sentence["terminators"]!.GetValue<string>());
        Assert.Equal(AgentLearning.FullWidthTerminators, sentence["fullWidth"]!.GetValue<string>());
        Assert.Equal(AgentLearning.ClosingMarks, sentence["closing"]!.GetValue<string>());
        Assert.Equal(AgentLearning.Abbreviations, sentence["abbreviations"]!.AsArray().Select(item => item!.GetValue<string>()));
        var turns = ReadProject(vectors["project"]!.GetValue<string>()).AgentThread!.Turns;
        var skills = vectors["skills"]!.AsArray().Select(skill => skill!.GetValue<string>()).ToHashSet();
        foreach (var vector in vectors["cases"]!.AsArray())
        {
            var offer = AgentLearning.Read(vector!["learn"], skills, turns);
            var actual = offer is null ? null : OfferJson(offer);
            Assert.True(JsonNode.DeepEquals(vector["expected"], actual), vector["name"]!.GetValue<string>());
        }
    }

    [Fact]
    public void NamesChangeKindsAndRecentDecisions()
    {
        var vectors = Fixture("fixtures/learnings/cases.json");
        foreach (var vector in vectors["kinds"]!.AsArray())
        {
            var patch = vector!["paths"]!.AsArray().Select(path => new AgentPatch(path!.GetValue<string>(), default, default)).ToArray();
            Assert.Equal(vector["kind"]!.GetValue<string>(), AgentLearning.Kind(patch));
        }
        var thread = ReadProject(vectors["project"]!.GetValue<string>()).AgentThread!;
        Assert.Equal(AgentLearning.MaxDecisions, vectors["maxDecisions"]!.GetValue<int>());
        Assert.True(JsonNode.DeepEquals(vectors["decisions"], AgentLearning.RecentDecisions(thread)));
        var skills = vectors["skills"]!.AsArray().Select(skill => skill!.GetValue<string>());
        Assert.True(JsonNode.DeepEquals(vectors["block"], AgentLearning.RequestBlock(vectors["currentTurn"]!.GetValue<string>(), skills, thread)));

        // An old edit undone after 20 newer keeps is listed first; Claude mode's automatic keep is no decision.
        var recent = vectors["recentDecisions"]!;
        var decided = ReadProject(recent["project"]!.GetValue<string>()).AgentThread!;
        Assert.True(JsonNode.DeepEquals(recent["expected"], AgentLearning.RecentDecisions(decided)));
        Assert.Empty(AgentLearning.RecentDecisions(null));
    }

    [Fact]
    public void MarksApprovedPassagesInTheSkillFromTheSharedVector()
    {
        var vector = Fixture("fixtures/learnings/notes-cases.json");
        var learnings = vector["learnings"]!.AsArray().Select(node =>
        {
            var approvedAt = DateTimeOffset.Parse(node!["approvedAt"]!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture);
            var passage = node["passage"]!.GetValue<string>();
            return new Learning(node["id"]!.GetValue<string>(), passage, node["skill"]!.GetValue<string>(), [], "p", "t1", "claude-code", "default",
                approvedAt, AgentLearning.ReadState(node["state"]!.GetValue<string>())!.Value, Passage: passage, ApprovedAt: approvedAt,
                Offset: node["offset"]?.GetValue<int>());
        }).ToArray();
        var notes = AgentLearning.LearnedNotes(vector["markdown"]!.GetValue<string>(), vector["skill"]!.GetValue<string>(), learnings);
        var expected = vector["expected"]!.AsArray();
        Assert.Equal(expected.Select(item => (item!["id"]!.GetValue<string>(), item["line"]!.GetValue<int>(), item["passage"]!.GetValue<string>())),
            notes.Select(note => (note.Id, note.Line, note.Passage)));
        foreach (var day in vector["days"]!.AsArray())
        {
            DateTime Local(string key) => DateTime.Parse(day![key]!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture);
            Assert.Equal(vector["note"]!.GetValue<string>().Replace("{day}", day!["day"]!.GetValue<string>()),
                AgentLearning.LearnedLabel(Local("approvedAt"), Local("now")));
        }
    }

    [Fact]
    public void OnlyTheCreatorsKeepAndUndoAreDecisions()
    {
        var project = ReadProject(Fixture("fixtures/learnings/cases.json")["project"]!.GetValue<string>());
        var automatic = AgentTurns.Keep(project, "t4", automatic: true);
        Assert.DoesNotContain(AgentLearning.RecentDecisions(automatic.AgentThread), node => node!["changeId"]!.GetValue<string>() == "t4-c1");
        var at = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
        var kept = AgentTurns.Keep(project, "t4", at);
        Assert.Equal(at, kept.AgentThread!.Turns[^1].Changes[0].DecidedAt);
        Assert.Equal("t4-c1", AgentLearning.RecentDecisions(kept.AgentThread)[0]!["changeId"]!.GetValue<string>());
        var undone = AgentTurns.Undo(project, AgentTurns.PlanUndo(project, "t4", "t4-c1"), confirmed: true, at: at);
        var first = AgentLearning.RecentDecisions(undone.AgentThread)[0]!;
        Assert.Equal(("t4-c1", "undo"), (first["changeId"]!.GetValue<string>(), first["decision"]!.GetValue<string>()));
    }

    [Fact]
    public void AppliesQuotedPassagesFromTheSharedVectors()
    {
        var vectors = Fixture("fixtures/learnings/apply-cases.json");
        Assert.Equal(SkillPassages.MaxPassages, vectors["maxPassages"]!.GetValue<int>());
        Assert.Equal(SkillPassages.NotSavedPrefix, vectors["notSavedPrefix"]!.GetValue<string>());
        foreach (var failure in Enum.GetValues<SkillPassages.Failure>())
            Assert.Equal(vectors["reasons"]![Wire(failure)]!.GetValue<string>(), SkillPassages.Reason(failure));
        foreach (var vector in vectors["cases"]!.AsArray())
        {
            var name = vector!["name"]!.GetValue<string>();
            var recipe = (vector["recipe"] ?? vectors["recipe"])!.GetValue<string>();
            try
            {
                var applied = SkillPassages.Applied(vector["edit"], recipe);
                Assert.True(vector["expected"]?.GetValue<string>() == applied.Text, name);
                if (vector["offset"]?.GetValue<int>() is { } offset)
                    Assert.True(applied.Offset == offset && applied.Passage == vector["passage"]!.GetValue<string>(), name);
            }
            catch (SkillPassages.FailureException failure)
            {
                Assert.True(vector["error"]?.GetValue<string>() == Wire(failure.Failure), name);
            }
        }
    }

    /// <summary>P6: every write reads the file and checks its row under the lock, so no bulk save can put back a stale list.</summary>
    [Fact]
    public void TheStoreHasNoBulkSave() => Assert.DoesNotContain(
        typeof(LearningsStore).GetMethods(System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance),
        method => method.Name == "Save");

    [Fact]
    public void ReadsAndWritesTheLearningsFile()
    {
        var data = Temporary();
        try
        {
            var store = new LearningsStore(data);
            Assert.Empty(store.Load());
            var sample = FixtureLoader.ReadText("fixtures/learnings/learnings.json");
            Directory.CreateDirectory(data);
            File.WriteAllText(store.FilePath, sample);
            var learnings = store.Load();
            Assert.Equal([LearningState.Offered, LearningState.Approved, LearningState.Declined, LearningState.NotSaved], learnings.Select(item => item.State));
            Assert.Equal(["t2-c1", "t3-c1"], learnings[1].Evidence.Select(item => item.ChangeId));
            Assert.Equal("Claude quoted a passage that isn’t in the skill.", learnings[3].Reason);
            Assert.Equal(1, LearningsStore.OfferedCount(learnings));
            // An unchanged row rewrites the whole file through the store's writer.
            store.Update(learnings[0].Id, learning => learning);
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(sample), JsonNode.Parse(File.ReadAllText(store.FilePath))));

            File.WriteAllText(store.FilePath, """{"schema":"voxclip-learnings/2","learnings":[]}""");
            Assert.Throws<LearningsStore.ReadException>(() => store.Load());
            var offer = AgentLearning.Offer.Create("Keep it short.", "hook", [new(LearningEvidenceKind.Said, "t1", null, "Keep it short.")])!;
            Assert.Throws<LearningsStore.ReadException>(() => store.Add(offer, "p", "t1", "claude-code", "default", DateTimeOffset.UtcNow));
            Assert.Contains("voxclip-learnings/2", File.ReadAllText(store.FilePath));
        }
        finally { if (Directory.Exists(data)) Directory.Delete(data, true); }
    }

    [Fact]
    public void RewordsRetargetsDeclinesAndRestoresAnOffer()
    {
        var data = Temporary();
        try
        {
            var store = new LearningsStore(data);
            var skills = new SkillEditorStore(FixtureLoader.SharedRoot, data);
            var offer = AgentLearning.Offer.Create("Keep it short.", "hook", [new(LearningEvidenceKind.Said, "t1", null, "Keep it short.")])!;
            var added = store.Add(offer, "p", "t1", "claude-code", "default", DateTimeOffset.UtcNow);
            Assert.Equal(LearningState.Offered, added.State);
            Assert.Equal("Keep it under a minute.", store.Reword(added.Id, "  Keep it under a minute.  ").Rule);
            Assert.Throws<SkillEditorStore.EditException>(() => store.Reword(added.Id, new string('x', 201)));
            Assert.Throws<SkillEditorStore.EditException>(() => store.Retarget(added.Id, "missing", skills));
            Assert.Equal("captions", store.Retarget(added.Id, "captions", skills).Skill);
            Assert.Equal(LearningState.Declined, store.Decline(added.Id).State);
            Assert.Equal(LearningState.Offered, store.Restore(added.Id).State);
            Assert.Equal(["Keep it under a minute."], store.Load().Select(item => item.Rule));
        }
        finally { if (Directory.Exists(data)) Directory.Delete(data, true); }
    }

    [Fact]
    public async Task OffersALearningFromTheCreatorsWords()
    {
        var replay = Fixture("fixtures/agent-chat/replays/learnings.json");
        var words = replay["words"]!;
        var skill = replay["skill"]!.GetValue<string>();
        var data = Temporary();
        try
        {
            var connector = new ScriptedConnector(new ScriptedConnector.Reply[] { (request, model, _) =>
            {
                var block = LearningsBlock(request.Instruction)!;
                var turnId = block["turnId"]!.GetValue<string>();
                Assert.Contains(block["skills"]!.AsArray(), name => name!.GetValue<string>() == skill);
                return Done(words["reply"]!.GetValue<string>(), model, new JsonObject
                {
                    ["rule"] = words["rule"]!.GetValue<string>(), ["skill"] = skill,
                    ["evidence"] = new JsonArray(new JsonObject { ["kind"] = "said", ["turnId"] = turnId, ["changeId"] = null })
                });
            } });
            var session = LearningSession(connector, data, null);
            await session.SendAsync(new(words["message"]!.GetValue<string>(), []), Cancellation);
            var turn = session.Project.AgentThread!.Turns[^1];
            Assert.NotEqual(AgentTurnState.Failed, turn.State);
            var learning = Assert.Single(new LearningsStore(data).Load());
            Assert.Equal((words["rule"]!.GetValue<string>(), skill, LearningState.Offered), (learning.Rule, learning.Skill, learning.State));
            Assert.Equal((turn.Id, session.Project.Id, "claude-code", "fixture"), (learning.TurnId, learning.ProjectId, learning.Connector, learning.Model));
            Assert.Equal(new LearningEvidence(LearningEvidenceKind.Said, turn.Id, null, words["message"]!.GetValue<string>()), Assert.Single(learning.Evidence));
            Assert.DoesNotContain(words["rule"]!.GetValue<string>(), ProjectSerialization.Serialize(session.Project));
        }
        finally { if (Directory.Exists(data)) Directory.Delete(data, true); }
    }

    [Fact]
    public async Task OffersALearningFromTwoUndosAndDropsAnInvalidOffer()
    {
        var replay = Fixture("fixtures/agent-chat/replays/learnings.json");
        var undos = replay["undos"]!;
        var invalid = replay["invalid"]!;
        var decisions = Fixture("fixtures/learnings/cases.json")["decisions"];
        var data = Temporary();
        try
        {
            var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
            {
                (request, model, _) =>
                {
                    Assert.True(JsonNode.DeepEquals(decisions, LearningsBlock(request.Instruction)!["decisions"]));
                    return Done(undos["reply"]!.GetValue<string>(), model, new JsonObject
                    {
                        ["rule"] = undos["rule"]!.GetValue<string>(), ["skill"] = replay["skill"]!.GetValue<string>(), ["evidence"] = undos["evidence"]!.DeepClone()
                    });
                },
                (_, model, _) => Done(invalid["reply"]!.GetValue<string>(), model, new JsonObject
                {
                    ["rule"] = invalid["rule"]!.GetValue<string>(), ["skill"] = invalid["skill"]!.GetValue<string>(),
                    ["evidence"] = new JsonArray(new JsonObject { ["kind"] = "said", ["turnId"] = "t1", ["changeId"] = null })
                })
            });
            var session = LearningSession(connector, data, ReadProject(replay["thread"]!.GetValue<string>()).AgentThread);
            await session.SendAsync(new(undos["message"]!.GetValue<string>(), []), Cancellation);
            await session.SendAsync(new(invalid["message"]!.GetValue<string>(), []), Cancellation, startsNewTurn: true);
            Assert.Equal(invalid["reply"]!.GetValue<string>(), session.Project.AgentThread!.Turns[^1].Summary);
            Assert.NotEqual(AgentTurnState.Failed, session.Project.AgentThread.Turns[^1].State);
            var learning = Assert.Single(new LearningsStore(data).Load());
            Assert.Equal(undos["rule"]!.GetValue<string>(), learning.Rule);
            Assert.Equal(["Music · louder bed", "Music · louder bed"], learning.Evidence.Select(item => item.Summary));
        }
        finally { if (Directory.Exists(data)) Directory.Delete(data, true); }
    }

    private static JsonObject OfferJson(AgentLearning.Offer offer) => new()
    {
        ["rule"] = offer.Rule, ["skill"] = offer.Skill, ["evidence"] = new JsonArray([.. offer.Evidence.Select(AgentLearning.ToJson)])
    };

    private static string Wire(SkillPassages.Failure failure) => failure switch
    {
        SkillPassages.Failure.NoMatch => "noMatch", SkillPassages.Failure.Ambiguous => "ambiguous", SkillPassages.Failure.Overlap => "overlap",
        SkillPassages.Failure.Header => "header", SkillPassages.Failure.Unchanged => "unchanged", _ => "invalid"
    };

    private static string Begin(LearningsStore store, Learning learning) => store.Begin(learning.Id, learning.Rule, learning.Skill,
        SkillPassages.Hash(new SkillEditorStore(FixtureLoader.SharedRoot, store.Data).Library().Entries.Single(entry => entry.Name == learning.Skill).Markdown),
        new SkillEditorStore(FixtureLoader.SharedRoot, store.Data)).Request!;

    private static Learning Settle(LearningsStore store, SkillEditorStore skills, Learning learning, JsonObject edit)
    {
        var request = Begin(store, learning);
        Assert.NotNull(store.Record(learning.Id, request, edit).Reply);
        return store.Approve(learning.Id, request, skills);
    }

    /// <summary>N4: two stores on one library take turns, so a Decline can't land between an approval's skill save and its final write.</summary>
    [Fact]
    public void SameLibraryStoresTakeTurns()
    {
        var vector = Fixture("fixtures/learnings/transitions.json");
        var data = Temporary();
        try
        {
            LearningsStore first = new(data), second = new(data);
            var skills = new SkillEditorStore(FixtureLoader.SharedRoot, data);
            var offer = AgentLearning.Offer.Create("Keep music at least 12 dB under my voice.", "music-bed",
                [new(LearningEvidenceKind.Said, "t1", null, "Keep the music low.")])!;
            var learning = first.Add(offer, "p", "t1", "claude-code", "default", DateTimeOffset.UtcNow);
            var request = Begin(first, learning);
            first.Record(learning.Id, request, (JsonObject)vector["edit"]!.DeepClone());
            string? outcome = null;
            using var done = new ManualResetEventSlim();
            first.Serialized(() =>
            {
                var other = new Thread(() =>
                {
                    try { outcome = $"declined {second.Decline(learning.Id).State}"; }
                    catch (SkillEditorStore.EditException error) { outcome = error.Message; }
                    done.Set();
                });
                other.Start();
                Assert.False(done.Wait(300, Cancellation), "The second store waits for the first");
                return first.Approve(learning.Id, request, skills);
            });
            done.Wait(Cancellation);
            Assert.Equal("This rule is already in the skill.", outcome);
            Assert.Equal(LearningState.Approved, first.Load().Single().State);
            Assert.Single(skills.History("music-bed"));
        }
        finally { if (Directory.Exists(data)) Directory.Delete(data, true); }
    }

    [Fact]
    public void ApprovalWritesAreCompareAndSetFromTheSharedVector()
    {
        var vector = Fixture("fixtures/learnings/transitions.json");
        var errors = vector["errors"]!.AsObject();
        var reasons = vector["reasons"]!.AsObject();
        Assert.Equal(vector["recipeHash"]!["sha256"]!.GetValue<string>(), SkillPassages.Hash(vector["recipeHash"]!["text"]!.GetValue<string>()));
        var other = SkillPassages.Hash("Another recipe.\n");
        foreach (var item in vector["cases"]!.AsArray().Select(node => node!.AsObject()))
        {
            var name = item["name"]!.GetValue<string>();
            var data = Temporary();
            try
            {
                var store = new LearningsStore(data);
                var skills = new SkillEditorStore(FixtureLoader.SharedRoot, data);
                var learning = vector["learning"]!.DeepClone().AsObject();
                var from = item["from"]!.AsObject();
                foreach (var field in new[] { "state", "request", "reason" }) if (from[field] is { } value) learning[field] = value.DeepClone();
                if (from["reply"] is JsonObject custom) learning["reply"] = custom.DeepClone();
                else if (from["reply"]?.GetValue<bool>() == true) learning["reply"] = vector["edit"]!.DeepClone();
                var skill = learning["skill"]!.GetValue<string>();
                if (from["manual"] is JsonObject manual)
                    skills.Save(skills.Library().Entries.Single(entry => entry.Name == skill).Markdown
                        .Replace(manual["old"]!.GetValue<string>(), manual["new"]!.GetValue<string>(), StringComparison.Ordinal), editing: skill);
                var quoted = skills.Library().Entries.Single(entry => entry.Name == skill).Markdown;
                if (from["pending"]?.GetValue<bool>() == true)
                {
                    // The mark Approve writes just before it saves the skill, with the passage and where it lands.
                    var applied = SkillPassages.Applied(vector["edit"]!.DeepClone(), quoted);
                    learning["pending"] = new JsonObject { ["skill"] = skill, ["sha256"] = SkillPassages.Hash(applied.Text) };
                    learning["passage"] = applied.Passage;
                    learning["offset"] = applied.Offset;
                }
                if (from["recipe"]?.GetValue<string>() is { } recipeKind) learning["recipe"] = recipeKind == "other" ? other : SkillPassages.Hash(quoted);
                Directory.CreateDirectory(data);
                File.WriteAllText(store.FilePath, new JsonObject { ["schema"] = LearningsStore.Schema, ["learnings"] = new JsonArray(learning) }.ToJsonString());
                var before = store.Load().Single();
                if (from["saved"]?.GetValue<bool>() == true)
                {
                    var recipe = skills.Library().Entries.Single(entry => entry.Name == before.Skill).Markdown;
                    skills.Save(SkillPassages.Apply(vector["edit"]!.DeepClone(), recipe), editing: before.Skill);
                }
                string? Arg(string key) => item[key]?.GetValue<string>();
                // "none": no skill store; "empty": a store whose shipped skills are missing, so only the creator's own copies read.
                var opSkills = Arg("skills") switch
                {
                    "none" => null,
                    "empty" => new SkillEditorStore(Path.Combine(data, "missing-shared"), data),
                    _ => skills
                };
                string? thrown = null;
                var discarded = false;
                try
                {
                    _ = item["op"]!.GetValue<string>() switch
                    {
                        "begin" => store.Begin(before.Id, Arg("rule") ?? before.Rule, Arg("skill") ?? before.Skill,
                            Arg("recipe") == "other" ? other : SkillPassages.Hash(quoted), opSkills!),
                        "record" => store.Record(before.Id, Arg("request")!, vector["edit"]!.DeepClone().AsObject()),
                        "approve" => store.Approve(before.Id, Arg("request")!, opSkills!),
                        "notSaved" => store.NotSaved(before.Id, Arg("request")!, "VoxClip couldn’t reach the connector."),
                        "reword" => store.Reword(before.Id, Arg("rule")!, opSkills),
                        "retarget" => store.Retarget(before.Id, Arg("skill")!, opSkills!),
                        "decline" => store.Decline(before.Id, opSkills),
                        "recover" => store.Recover(opSkills!).Single(),
                        "load" => before,
                        "restore" => store.Restore(before.Id, opSkills),
                        var op => throw new InvalidOperationException($"Unknown op {op}")
                    };
                }
                catch (LearningsStore.SupersededException) { discarded = true; }
                catch (SkillEditorStore.EditException error) { thrown = error.Message; }
                var after = store.Load().Single();
                var expect = item["expect"]!.AsObject();
                Assert.True(AgentLearning.ReadState(expect["state"]!.GetValue<string>()) == after.State, name);
                switch (expect["request"]?.GetValue<string>())
                {
                    case "new": Assert.True(after.Request is not null && after.Request != before.Request, name); break;
                    case "kept": Assert.True(after.Request is not null && after.Request == before.Request, name); break;
                    default: Assert.True(after.Request is null, name); break;
                }
                Assert.True(expect["error"]?.GetValue<string>() is not { } key ? thrown is null : thrown == errors[key]!.GetValue<string>(), name);
                Assert.True(discarded == (expect["discarded"]?.GetValue<bool>() ?? false), name);
                if (expect["reply"]?.GetValue<bool>() is { } reply) Assert.True(after.Reply is not null == reply, name);
                if (expect["interrupted"]?.GetValue<bool>() is { } interrupted) Assert.True(after.Interrupted == interrupted, name);
                if (expect["pending"]?.GetValue<bool>() is { } pending) Assert.True(after.Pending is not null == pending, name);
                if (expect["reason"]?.GetValue<string>() is { } reason) Assert.True(after.Reason == reasons[reason]!.GetValue<string>(), name);
                if (expect["versions"]?.GetValue<int>() is { } versions) Assert.True(skills.History(before.Skill).Count == versions, name);
                if (expect["passage"]?.GetValue<string>() is { } passage)
                    Assert.True(after.Passage == passage && after.Version == expect["version"]!.GetValue<int>() && after.ApprovedAt is not null, name);
                if (expect["offset"]?.GetValue<int>() is { } offset) Assert.True(after.Offset == offset, name);
            }
            finally { if (Directory.Exists(data)) Directory.Delete(data, true); }
        }
    }

    [Fact]
    public async Task ApprovingWorksTheRuleIntoTheSkillAsANewVersion()
    {
        var replay = Fixture("fixtures/agent-chat/replays/learnings.json");
        var skill = replay["skill"]!.GetValue<string>();
        var rule = replay["words"]!["rule"]!.GetValue<string>();
        var reworded = replay["reword"]!["rule"]!.GetValue<string>();
        var data = Temporary();
        try
        {
            var store = new LearningsStore(data);
            var skills = new SkillEditorStore(FixtureLoader.SharedRoot, data);
            var shipped = skills.Library().Entries.Single(entry => entry.Name == skill).Markdown;
            Learning Offer(string text) => store.Add(AgentLearning.Offer.Create(text, skill, [new(LearningEvidenceKind.Said, "t1", null, text)])!,
                "p", "t1", "claude-code", "fixture", DateTimeOffset.UtcNow);
            static Task<RawCompletion> Edit(JsonNode edit, string model) =>
                Task.FromResult(new RawCompletion(null, edit.DeepClone().AsObject(), model, new StopKind.Complete(), null, null));
            var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
            {
                (request, model, _) =>
                {
                    Assert.True(request.Tag == "learn-into-skill-v1" && request.ExactSingleSend);
                    Assert.Contains(rule, request.Instruction);
                    Assert.Contains("Keep music well\\nunder the voice", request.Instruction);
                    Assert.DoesNotContain(rule, request.System);
                    return Edit(replay["notSaved"]!["edit"]!, model);
                },
                (_, model, _) => Edit(replay["approve"]!["edit"]!, model),
                (request, model, _) =>
                {
                    Assert.Contains(reworded, request.Instruction);
                    return Edit(replay["reword"]!["edit"]!, model);
                }
            });

            var first = Offer(rule);
            var notSaved = await AgentSkillDraft.PrepareLearningAsync(first, skills, FixtureLoader.SharedRoot, connector, Cancellation);
            Assert.Null(notSaved.MaximumUsd);
            var failed = Settle(store, skills, first, await notSaved.SendEditAsync(false, Cancellation));
            Assert.Equal((LearningState.NotSaved, replay["notSaved"]!["reason"]!.GetValue<string>()), (failed.State, failed.Reason));
            Assert.Empty(skills.History(skill));
            Assert.Equal(shipped, skills.Library().Entries.Single(entry => entry.Name == skill).Markdown);

            var prepared = await AgentSkillDraft.PrepareLearningAsync(failed, skills, FixtureLoader.SharedRoot, connector, Cancellation);
            var approved = Settle(store, skills, first, await prepared.SendEditAsync(false, Cancellation));
            Assert.Equal((LearningState.Approved, (string?)null), (approved.State, approved.Reason));
            var recipe = skills.Library().Entries.Single(entry => entry.Name == skill);
            Assert.True(recipe.IsOverride);
            Assert.Contains(replay["approve"]!["expectedContains"]!.GetValue<string>(), recipe.Markdown);
            Assert.Equal([shipped], skills.History(skill).Select(version => version.Markdown));

            var second = store.Reword(Offer(rule).Id, reworded);
            var rewordedPrepared = await AgentSkillDraft.PrepareLearningAsync(second, skills, FixtureLoader.SharedRoot, connector, Cancellation);
            Assert.Equal(LearningState.Approved, Settle(store, skills, second, await rewordedPrepared.SendEditAsync(false, Cancellation)).State);
            var latest = skills.Library().Entries.Single(entry => entry.Name == skill).Markdown;
            Assert.EndsWith(reworded + "\n", latest);
            Assert.Contains(replay["approve"]!["expectedContains"]!.GetValue<string>(), latest);
            Assert.Equal(2, skills.History(skill).Count);

            var billed = new ScriptedConnector(new ScriptedConnector.Reply[] { (request, model, _) =>
            {
                Assert.True(request.AgentChatKeyApproved && request.ClaudeBudgetUsd > 0);
                return Edit(replay["reword"]!["edit"]!, model);
            } }, authMethod: "api_key");
            var quote = await AgentSkillDraft.PrepareLearningAsync(second, skills, FixtureLoader.SharedRoot, billed, Cancellation);
            Assert.True(quote.MaximumUsd > 0);
            await Assert.ThrowsAsync<SkillEditorStore.EditException>(() => quote.SendEditAsync(false, Cancellation));
            Assert.Empty(billed.Requests);
            Assert.True(JsonNode.DeepEquals(replay["reword"]!["edit"], await quote.SendEditAsync(true, Cancellation, keyApproved: true)));

            Assert.Equal(LearningState.Declined, store.Decline(Offer("Keep music out of quiet lines.").Id).State);
            Assert.Equal([LearningState.Approved, LearningState.Approved, LearningState.Declined], store.Load().Select(item => item.State));
        }
        finally { if (Directory.Exists(data)) Directory.Delete(data, true); }
    }

    private static AgentChatSession LearningSession(ScriptedConnector connector, string data, AgentThread? thread)
    {
        var project = ReadProject("fixtures/projects/clip-from-long-take.voxclip");
        if (thread is not null) project = project with { AgentThread = thread };
        return new(project, FixtureLoader.SharedRoot, connector, "fixture") { Learnings = new LearningsStore(data) };
    }

    private static Task<RawCompletion> Done(string say, string model, JsonObject learn) => Task.FromResult(new RawCompletion(null,
        new JsonObject { ["say"] = say, ["calls"] = new JsonArray(), ["done"] = true, ["learn"] = learn }, model, new StopKind.Complete(), null, null));

    private static JsonNode? LearningsBlock(string instruction)
    {
        const string heading = "SKILLS AND RECENT KEEP AND UNDO DECISIONS (data)\n";
        var start = instruction.IndexOf(heading, StringComparison.Ordinal);
        if (start < 0) return null;
        var line = instruction[(start + heading.Length)..].Split('\n')[0];
        return JsonNode.Parse(line);
    }
}
