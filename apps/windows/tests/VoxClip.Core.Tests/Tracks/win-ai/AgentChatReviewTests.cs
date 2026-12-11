using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

public sealed class AgentChatReviewTests
{
    [Fact]
    public void ContextShowsWhatChanged()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/change-context.json"))!.AsArray();
        foreach (var vector in vectors)
        {
            var patch = vector!["patch"]!.Deserialize<AgentPatch>(new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
            var change = new AgentChange("change", "Change", "Edit", AgentChangeState.Applied, [patch]);
            var context = AgentChangeContext.Build(change, project);
            static string Display(AgentChangeContext.Segment segment) =>
                (segment.Mark == AgentChangeContext.Mark.Removed ? "-" : segment.Mark == AgentChangeContext.Mark.Added ? "+" : "") + segment.Text;
            Assert.Equal(vector["before"]!.Deserialize<string[]>(), context.Before.Select(Display));
            Assert.Equal(vector["after"]!.Deserialize<string[]>(), context.After.Select(Display));
        }
    }

    [Fact]
    public void DeletedOverlayPreviewPlaysAroundWhereItWas()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/deleted-item-preview.json"))!;
        var source = ProjectSerialization.Deserialize(FixtureLoader.ReadText(vector["project"]!.GetValue<string>()));
        var prior = VoxClip.Core.Domain.ContextDemo.ContextDemoProject.UpgradeToV4(source) with
            { ClipEffects = [JsonSerializer.SerializeToElement(vector["effect"])] };
        var after = prior with { ClipEffects = [] };
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(prior, after, "delete", "Remove title", "Remove title"));
        var at = vector["at"]!.GetValue<double>();
        var within = vector["within"]!.GetValue<double>();
        foreach (var played in new[] { prior, after })
        {
            var timeline = RenderCallerInputs.Timeline(played, null);
            var span = AgentChangeContext.PreviewSpan(change, played, timeline, null, prior);
            var mapped = timeline.MapTime(at);
            Assert.True(span.Start <= mapped && mapped <= span.End && span.Start >= mapped - within, $"{span}");
        }
    }

    [Fact]
    public void ReorderPreviewCoversTheFirstChangedJoin()
    {
        foreach (var vector in JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/reorder-preview.json"))!["cases"]!.AsArray())
        {
            var wire = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!["project"]!;
            wire["schemaVersion"] = 5;
            var parts = vector!["parts"]!.AsArray();
            wire["edits"]!["clips"]![0]!["parts"] = parts.DeepClone();
            wire["edits"]!["cutWordIds"] = vector["cut"]!.DeepClone();
            var prior = ProjectSerialization.Deserialize(wire.ToJsonString());
            wire["edits"]!["clips"]![0]!["parts"] = new JsonArray(vector["after"]!.AsArray().Select(index => parts[index!.GetValue<int>()]!.DeepClone()).ToArray());
            var after = ProjectSerialization.Deserialize(wire.ToJsonString());
            var clipId = prior.Edits.Clips[0].Id;
            var change = Assert.IsType<AgentChange>(AgentTurns.Change(prior, after, "order", "Reorder", "Reorder"));
            foreach (var before in new[] { true, false })
            {
                var project = before ? prior : after;
                var timeline = RenderCallerInputs.Timeline(project, clipId);
                var span = AgentChangeContext.PreviewSpan(change, project, timeline, clipId, prior);
                var name = vector["name"]!.GetValue<string>();
                Assert.True(Math.Abs(vector["start"]!.GetValue<double>() - span.Start) < 0.001, $"{name} {span}");
                Assert.True(Math.Abs(vector["end"]!.GetValue<double>() - span.End) < 0.001, $"{name} {span}");
            }
        }
    }

    /// <summary>revision-scope: another clip; revision-effect-scope: a title moved far from the change it revises.</summary>
    [Theory]
    [InlineData("revision-scope", false)]
    [InlineData("revision-scope", true)]
    [InlineData("revision-effect-scope", false)]
    [InlineData("revision-effect-scope", true)]
    public async Task AimedRevisionStaysInsideItsChange(string name, bool live)
    {
        var scope = JsonNode.Parse(FixtureLoader.ReadText($"fixtures/agent-chat/replays/{name}.json"))!;
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var wire = replay["project"]!;
        if (scope["wordIndex"] is { } wordIndex)
        {
            wire["transcript"]!["words"]![wordIndex.GetValue<int>()]!["id"] = scope["wordId"]!.GetValue<string>();
            wire["edits"]!["clips"]!.AsArray().Add(scope["clip"]!.DeepClone());
        }
        var project = ProjectSerialization.Deserialize(wire.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector([scope["setup"], scope["reply"]]), "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), cancellation);
        var turn = session.Project.AgentThread!.Turns.Last();
        var change = Assert.Single(turn.Changes);
        var edits = JsonSerializer.Serialize(session.Project.Edits);
        var effects = JsonSerializer.Serialize(session.Project.ClipEffects);
        using var runner = live ? ProcessAndCliTests.RevisionScopeRunner() : null;
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        if (runner is not null)
        {
            var connector = new LlmConnector(ConnectorId.ClaudeCode, AiTestSupport.Catalog(), http,
                new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);
            session = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, connector, "default");
        }
        await session.SendAsync(new(scope["message"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, change.Id)), cancellation);
        var refused = session.Project.AgentThread!.Turns.Last().Steps.First();
        Assert.False(refused.Ok, refused.Digest);
        Assert.Contains(scope["refusal"]!.GetValue<string>(), refused.Digest);
        Assert.Equal(edits, JsonSerializer.Serialize(session.Project.Edits));
        Assert.Equal(effects, JsonSerializer.Serialize(session.Project.ClipEffects));
        Assert.Equal(turn.Changes, session.Project.AgentThread!.Turns.First().Changes);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AimedRevisionTouchesOnlyItsChangesItems(bool live)
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/revision-items.json"))!;
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var cancellation = TestContext.Current.CancellationToken;
        foreach (var scope in vector["cases"]!.AsArray())
        {
            var name = scope!["name"]!.GetValue<string>();
            var wire = replay["project"]!.DeepClone().AsObject();
            if (scope["project"] is JsonObject overlay)
                foreach (var (key, value) in overlay) wire[key] = value?.DeepClone();
            var project = ProjectSerialization.Deserialize(wire.ToJsonString());
            JsonNode?[] setup = scope["earlier"] is { } earlier ? [earlier, scope["setup"]] : [scope["setup"]];
            var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector(setup), "fixture");
            foreach (var _ in setup) await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), cancellation);
            var turn = session.Project.AgentThread!.Turns.Last();
            var change = turn.Changes.Last();
            var saved = (JsonSerializer.Serialize(session.Project.Edits), JsonSerializer.Serialize(session.Project.ClipEffects),
                JsonSerializer.Serialize(session.Project.MotionCues));
            var before = session.Project;
            using var runner = live ? ProcessAndCliTests.RevisionScopeRunner() : null;
            using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
            var reply = JsonNode.Parse(scope["reply"]!.ToJsonString().Replace("{createdClip}", session.Project.Edits.Clips.Last().Id, StringComparison.Ordinal));
            ILlmConnector connector = runner is null ? new ScriptedConnector([reply])
                : new LlmConnector(ConnectorId.ClaudeCode, AiTestSupport.Catalog(), http, new MemoryKeys(null), new Redactor(),
                    processes: runner, binaryOverride: runner.BinaryPath);
            session = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, connector, live ? "default" : "fixture");
            await session.SendAsync(new(scope["message"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, change.Id)), cancellation);
            var step = session.Project.AgentThread!.Turns.Last().Steps.Last();
            if (scope["allowed"]!.GetValue<bool>())
            {
                Assert.True(step.Ok, $"{name}: {step.Digest}");
                Assert.Equal(2, session.Project.AgentThread.Turns.First(aimed => aimed.Id == turn.Id).Changes.Last().ReviewVersion);
                if (scope["keepsIds"]?.GetValue<bool>() == true)
                {
                    Assert.Equal(before.ClipEffects.Select(effect => effect.GetProperty("id").GetString()),
                        session.Project.ClipEffects.Select(effect => effect.GetProperty("id").GetString()));
                    Assert.Equal(before.MotionCues.Select(cue => cue.Id), session.Project.MotionCues.Select(cue => cue.Id));
                }
                // The effects and cues outside the aimed change stay as they were.
                bool Outside(string id) => !change.Patch.Any(patch => patch.Path.Contains($"[id={id}]", StringComparison.Ordinal));
                var effects = session.Project.ClipEffects.Select(effect => JsonSerializer.Serialize(effect)).ToList();
                var cues = session.Project.MotionCues.Select(cue => JsonSerializer.Serialize(cue)).ToList();
                Assert.All(before.ClipEffects.Where(effect => Outside(effect.GetProperty("id").GetString()!)),
                    effect => Assert.Contains(JsonSerializer.Serialize(effect), effects));
                Assert.All(before.MotionCues.Where(cue => Outside(cue.Id)), cue => Assert.Contains(JsonSerializer.Serialize(cue), cues));
            }
            else
            {
                Assert.False(step.Ok, $"{name}: {step.Digest}");
                Assert.Contains(vector["refusal"]!.GetValue<string>(), step.Digest);
                Assert.Equal(saved, (JsonSerializer.Serialize(session.Project.Edits), JsonSerializer.Serialize(session.Project.ClipEffects),
                    JsonSerializer.Serialize(session.Project.MotionCues)));
                Assert.Equal(turn.Changes, session.Project.AgentThread.Turns.First(aimed => aimed.Id == turn.Id).Changes);
            }
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AimedRevisionOfAnAgentClipKeepsFewerOfItsWords(bool live)
    {
        var scope = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/revision-created-clip.json"))!;
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var cancellation = TestContext.Current.CancellationToken;
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector([scope["setup"]]), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), cancellation);
        var turn = session.Project.AgentThread!.Turns.Last();
        var change = Assert.Single(turn.Changes);
        var clipId = session.Project.Edits.Clips.Last().Id;
        // A clip added by hand after the agent's clip stays behind it when the agent's clip is revised.
        var manual = scope["appendClip"]!.Deserialize(ProjectJsonContext.Default.ClipRange)!;
        session.UpdateProject(session.Project with { Edits = session.Project.Edits with { Clips = [.. session.Project.Edits.Clips, manual] } });
        var order = session.Project.Edits.Clips.Select(clip => clip.Id).ToArray();
        using var runner = live ? ProcessAndCliTests.RevisionScopeRunner() : null;
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        var reply = JsonNode.Parse(scope["reply"]!.ToJsonString().Replace("{createdClip}", clipId, StringComparison.Ordinal));
        ILlmConnector connector = runner is null ? new ScriptedConnector([reply])
            : new LlmConnector(ConnectorId.ClaudeCode, AiTestSupport.Catalog(), http, new MemoryKeys(null), new Redactor(),
                processes: runner, binaryOverride: runner.BinaryPath);
        session = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, connector, live ? "default" : "fixture");
        await session.SendAsync(new(scope["message"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, change.Id)), cancellation);
        var step = session.Project.AgentThread!.Turns.Last().Steps.Last();
        Assert.True(step.Ok, step.Digest);
        var clip = session.Project.Edits.Clips.Single(entry => entry.Id == clipId);
        Assert.Equal(scope["endWordId"]!.GetValue<string>(), clip.PlayParts[^1].EndWordId);
        Assert.Equal(order, session.Project.Edits.Clips.Select(entry => entry.Id));
        Assert.Equal(2, Assert.Single(session.Project.AgentThread.Turns.First().Changes).ReviewVersion);
    }

    [Fact]
    public void OlderChangeRowsReviseTheOneClipThatOwnsTheirCut()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/change-owner-cases.json"))!;
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        Assert.Equal(AgentTurns.OlderRevisionReason, vector["reason"]!.GetValue<string>());
        foreach (var item in vector["cases"]!.AsArray())
        {
            var name = item!["name"]!.GetValue<string>();
            var wire = replay["project"]!.DeepClone();
            var clips = wire["edits"]!["clips"]!.AsArray();
            clips.Add(vector["clip"]!.DeepClone());
            foreach (var removed in item["remove"]?.AsArray().Select(id => id!.GetValue<string>()) ?? [])
                clips.Remove(clips.Single(clip => clip!["id"]!.GetValue<string>() == removed));
            wire["edits"]!["cutWordIds"] = item["cut"]!.DeepClone();
            var turn = vector["turn"]!.DeepClone();
            turn["changes"] = new JsonArray(new JsonObject
            {
                ["id"] = "t1-c1", ["label"] = "Cut a word.", ["undoName"] = "Cut", ["state"] = "applied",
                ["patch"] = new JsonArray(new JsonObject { ["path"] = "/edits/cutWordIds", ["before"] = new JsonArray(), ["after"] = item["cut"]!.DeepClone() }),
            });
            wire["agentThread"] = new JsonObject { ["id"] = "thread", ["mode"] = "propose", ["turns"] = new JsonArray(turn) };
            wire["schemaVersion"] = 8;
            var project = ProjectSerialization.Deserialize(wire.ToJsonString());
            var change = project.AgentThread!.Turns[0].Changes[0];
            var owner = item["owner"]?.GetValue<string>();
            Assert.True(owner == AgentTurns.RevisionClipId(change, project), name);
            var proposal = JsonSerializer.SerializeToElement(new JsonObject
            {
                ["clipId"] = owner ?? "clip-main", ["reason"] = "Cut less.",
                ["cuts"] = new JsonArray(new JsonObject { ["startWord"] = 2, ["endWord"] = 2, ["kind"] = "other", ["reason"] = "Cut less." }),
            });
            var exception = Record.Exception(() => AgentAimBounds.Require(AgentAim.Change("t1", "t1-c1"), null, project, proposal, null, false));
            Assert.True((owner is null) == exception is VoxClip.Core.Services.Project.HarnessException, $"{name}: {exception?.Message}");
        }
    }

    [Fact]
    public async Task AimedRevisionReplacesOnlyTheSelectedChange()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["replies"]!.AsArray().Concat([replay["aimedRevisionReply"]])), "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), cancellation);
        var original = session.Project.AgentThread!.Turns.Last();
        var selected = original.Changes.Last();
        var basis = AgentTurns.Undo(session.Project, AgentTurns.PlanUndo(session.Project, original.Id, selected.Id));
        await session.SendAsync(new("Reconsider this word.", [], Aim: AgentAim.Change(original.Id, selected.Id)), cancellation);
        var revised = session.Project.AgentThread!.Turns.Single(turn => turn.Id == original.Id);
        Assert.Equal(original.Changes.SkipLast(1), revised.Changes.SkipLast(1));
        var replacement = revised.Changes.Last();
        Assert.Equal((selected.Id, 2, "Listen to the new join."), (replacement.Id, replacement.ReviewVersion, replacement.Check));
        var restored = AgentTurns.Undo(session.Project, AgentTurns.PlanUndo(session.Project, original.Id, selected.Id));
        Assert.Equal(JsonSerializer.Serialize(basis.Edits), JsonSerializer.Serialize(restored.Edits));
        var kept = AgentTurns.KeepChange(session.Project, original.Id, selected.Id);
        var keptTurn = kept.AgentThread!.Turns.Single(turn => turn.Id == original.Id);
        Assert.Equal(original.Changes.SkipLast(1), keptTurn.Changes.SkipLast(1));
        Assert.Equal(AgentReviewState.Kept, keptTurn.ReviewState(keptTurn.Changes.Last()));
    }

    /// <summary>The change card's Keep and its Undo of one change are the creator's decisions and record <c>decidedAt</c> (#113).
    /// Claude mode's own keep of a revised change records nothing.</summary>
    [Fact]
    public async Task CardDecisionsAreStampedButClaudeModesOwnKeepIsNot()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var cancellation = TestContext.Current.CancellationToken;
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["replies"]!.AsArray().AsEnumerable()), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), cancellation);
        var turn = session.Project.AgentThread!.Turns.Last();
        var first = turn.Changes.First();
        Assert.All(turn.Changes, change => Assert.Null(change.DecidedAt));
        var stamped = turn.Changes.Select(change => change.Id == first.Id).ToArray();
        var kept = AgentTurns.KeepChange(session.Project, turn.Id, first.Id);
        Assert.Equal(stamped, kept.AgentThread!.Turns.Last().Changes.Select(change => change.DecidedAt is not null));
        var undone = AgentTurns.Undo(session.Project, AgentTurns.PlanUndo(session.Project, turn.Id, first.Id), confirmed: true);
        Assert.Equal(stamped, undone.AgentThread!.Turns.Last().Changes.Select(change => change.DecidedAt is not null));

        var claude = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["replies"]!.AsArray().Concat([replay["aimedRevisionReply"]])), "fixture", defaultMode: AgentMode.Claude);
        await claude.SendAsync(new(replay["request"]!.GetValue<string>(), []), cancellation);
        var original = claude.Project.AgentThread!.Turns.Last();
        var selected = original.Changes.Last();
        await claude.SendAsync(new("Reconsider this word.", [], Aim: AgentAim.Change(original.Id, selected.Id)), cancellation);
        var revised = claude.Project.AgentThread!.Turns.Single(item => item.Id == original.Id);
        var replacement = revised.Changes.Last();
        Assert.Equal((2, AgentReviewState.Kept), (replacement.ReviewVersion, revised.ReviewState(replacement)));
        Assert.All(revised.Changes, change => Assert.Null(change.DecidedAt));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    [InlineData(5)]
    public async Task CheckedPartsKeepTheirOwnRows(int index)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-parts.json"))!;
        var entry = replay["cases"]![index]!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var setupStory = entry["setupStory"]?.GetValue<bool>() == true;
        var replies = entry["replies"]!.AsArray().AsEnumerable();
        if (setupStory) replies = replies.Prepend(replay["storyReply"]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        if (setupStory) await session.SendAsync(new("Set up the story.", []), TestContext.Current.CancellationToken);
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var turn = saved.AgentThread!.Turns.Last();
        Assert.True(turn.Steps.FirstOrDefault()?.Ok == true, string.Join("; ", turn.Steps.Select(step => step.Digest)));
        Assert.Equal(entry["checks"]!.AsArray().Select(check => check?.GetValue<string>()), turn.Changes.Select(change => change.Check));
        var flagged = turn.Changes.FirstOrDefault(change => change.Check is not null);
        var postUndo = flagged is null ? saved : AgentTurns.Undo(saved, AgentTurns.PlanUndo(saved, turn.Id, flagged.Id));
        var restoredStarts = entry["restoredStarts"]?.AsArray().Select(part => part!.GetValue<string>()) ?? ["w1", "w9", "w13"];
        Assert.Equal(restoredStarts, postUndo.Edits.Clips[0].PlayParts.Select(part => part.StartWordId));
    }

    [Theory]
    [InlineData("story")]
    [InlineData("stretch")]
    public async Task CheckedCreationKeepsDistinctReasons(string kind)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-parts.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector([replay[kind == "story" ? "checkedStoryReply" : "doubleCheckedStretchReply"]]), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var turn = saved.AgentThread!.Turns.Last();
        if (kind == "stretch")
        {
            Assert.False(Assert.Single(turn.Steps).Ok);
            Assert.Equal("clip-main", Assert.Single(saved.Edits.Clips).Id);
            return;
        }
        var created = Assert.Single(saved.Edits.Clips, clip => clip.Id != "clip-main");
        var creation = turn.Changes.First();
        Assert.Contains(creation.Patch, patch => patch.Path == $"/edits/clips[id={created.Id}]" && patch.BeforeMissing == true);
        Assert.Equal(["Does this story belong?", "Check the opening.", "Check the ending."], turn.Changes.Select(change => change.Check));
        Assert.Equal([AgentReviewState.NeedsYou, AgentReviewState.NeedsYou, AgentReviewState.NeedsYou], turn.Changes.Select(turn.ReviewState));
    }

    [Fact]
    public async Task RevisedStoryKeepsTheMovedPartCheck()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-parts.json"))!;
        var entry = replay["reorderedRevision"]!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector(entry["setup"]!.AsArray()), "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new("Set up two parts.", []), cancellation);
        await session.SendAsync(new("Name the story.", []), cancellation);
        var turnId = session.Project.AgentThread!.Turns.Last().Id;
        var reply = entry["reply"]!;
        reply["calls"]![0]!["args"]!["revises"] = turnId;
        var revision = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, new ScriptedConnector([reply]), "fixture");
        await revision.SendAsync(new("Switch the order.", []), cancellation);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(revision.Project));
        var turn = saved.AgentThread!.Turns.Single(turn => turn.Id == turnId);
        Assert.True(saved.AgentThread.Turns.Last().Steps.FirstOrDefault()?.Ok == true);
        var change = Assert.Single(turn.Changes);
        Assert.Equal((entry["check"]!.GetValue<string>(), entry["version"]!.GetValue<int>(), AgentReviewState.NeedsYou),
            (change.Check, change.ReviewVersion, turn.ReviewState(change)));
        Assert.Equal(entry["starts"]!.AsArray().Select(part => part!.GetValue<string>()),
            saved.Edits.Clips[0].PlayParts.Select(part => part.StartWordId));
    }

    [Theory]
    [InlineData("cut")]
    [InlineData("range")]
    [InlineData("new clip")]
    public async Task RevisedRowCarriesTheNewCheckAndVersion(string scenario)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        IEnumerable<JsonNode?> replies = scenario switch
        {
            "new clip" => [replay["revisionCreatedRangeSetup"]],
            "range" => replay["undoLaterKeptRangeReplies"]!.AsArray().Take(1),
            _ => replay["replies"]!.AsArray(),
        };
        var retainRange = scenario != "cut";
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var turnId = session.Project.AgentThread!.Turns.Last().Id;
        var reply = replay[retainRange ? "revisionRangeReply" : "revisionReply"]!;
        reply["calls"]![0]!["args"]!["revises"] = turnId;
        var clipId = session.Project.Edits.Clips.Last().Id;
        reply["calls"]![0]!["args"]!["clipId"] = clipId;
        var revision = new AgentChatSession(session.Project, FixtureLoader.SharedRoot,
            new ScriptedConnector(new[] { reply }.AsEnumerable()), "fixture");
        await revision.SendAsync(new(retainRange ? "Name this version." : "Try the adjacent word instead.", []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(revision.Project));
        var turn = saved.AgentThread!.Turns.Single(entry => entry.Id == turnId);
        Assert.True(saved.AgentThread.Turns.Last().Steps.FirstOrDefault()?.Ok == true);
        var change = Assert.Single(turn.Changes);
        Assert.Equal(retainRange ? "Does the current ending work?" : "Listen to the new join.", change.Check);
        Assert.Equal(2, change.ReviewVersion);
        Assert.Equal(AgentReviewState.NeedsYou, turn.ReviewState(change));
        if (retainRange)
        {
            var clip = Assert.Single(saved.Edits.Clips, clip => clip.Id == clipId);
            Assert.Equal("The paper desk", clip.Title);
            Assert.Equal("w12", clip.EndWordId);
        }
    }

    [Fact]
    public async Task KeepingClipFromChangesClearsItsPendingBadge()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["keepClipReplies"]!.AsArray().AsEnumerable()), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var proposed = session.Project;
        var turn = proposed.AgentThread!.Turns.Last();
        var clipId = Assert.Single(turn.ProposedClips!).Id;
        Assert.True(AgentClipReference.IsPendingChatClip(proposed, clipId));
        var clipRow = Assert.Single(turn.Changes, change => turn.ReviewState(change) == AgentReviewState.Applied);
        foreach (var kept in new[] { AgentTurns.KeepChange(proposed, turn.Id, clipRow.Id), AgentTurns.KeepSafe(proposed) })
        {
            var pending = kept.AgentThread!.Turns.Last();
            Assert.False(AgentClipReference.IsPendingChatClip(kept, clipId));
            Assert.True(Assert.Single(pending.ProposedClips!).WasKept);
            Assert.True(pending.IsPending);
            Assert.Equal([AgentReviewState.Kept, AgentReviewState.NeedsYou], pending.Changes.Select(pending.ReviewState));
        }
    }

    [Fact]
    public async Task ConfirmedTurnUndoPreservesTheKeptCut()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["undoKeptReplies"]!.AsArray().AsEnumerable()), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var kept = AgentTurns.KeepSafe(session.Project);
        var turn = kept.AgentThread!.Turns.Last();
        Assert.Equal([AgentReviewState.NeedsYou, AgentReviewState.Kept], turn.Changes.Select(turn.ReviewState));
        var plan = AgentTurns.PlanUndo(kept, turn.Id);
        var undone = AgentTurns.Undo(kept, plan, confirmed: true);
        Assert.Equal(["w5"], undone.Edits.CutWordIds);
    }

    [Fact]
    public async Task TurnUndoAsksBeforeUndoingALaterKeptRange()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["undoLaterKeptRangeReplies"]!.AsArray().AsEnumerable()), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var first = session.Project.AgentThread!.Turns.Last();
        await session.SendAsync(new("Trim the ending again.", []), TestContext.Current.CancellationToken);
        var later = session.Project.AgentThread!.Turns.Last();
        var laterChange = Assert.Single(later.Changes);
        var kept = AgentTurns.Keep(session.Project, later.Id);

        var plan = AgentTurns.PlanUndo(kept, first.Id);
        Assert.True(plan.RequiresConfirmation);
        var dependency = Assert.Single(plan.Dependants);
        Assert.Equal(later.Id, dependency.TurnId);
        Assert.Equal(laterChange.Id, dependency.ChangeId);
    }

    [Fact]
    public async Task TurnUndoRefusesToOverwriteAKeptRange()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["undoKeptRangeReplies"]!.AsArray().AsEnumerable()), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var kept = AgentTurns.KeepSafe(session.Project);
        var turn = kept.AgentThread!.Turns.Last();
        Assert.Equal([AgentReviewState.NeedsYou, AgentReviewState.Kept], turn.Changes.Select(turn.ReviewState));
        var refusal = Assert.Throws<AgentTurnException>(() => AgentTurns.PlanUndo(kept, turn.Id));
        Assert.Equal(AgentTurnError.Unavailable, refusal.Error);
    }

    [Fact]
    public async Task AFlagDoesNotClaimTheSafeEditBesideIt()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["replies"]!.AsArray().AsEnumerable()), "fixture");

        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var turn = saved.AgentThread!.Turns.Last();
        Assert.True(turn.Steps.FirstOrDefault()?.Ok == true, string.Join("; ", turn.Steps.Select(step => step.Digest)));
        Assert.Equal([AgentReviewState.Applied, AgentReviewState.NeedsYou], turn.Changes.Select(turn.ReviewState));
        Assert.Equal([null, replay["reason"]!.GetValue<string>()], turn.Changes.Select(change => change.Check));
        Assert.Equal([1, 1], turn.Changes.Select(change => change.ReviewVersion));
        Assert.Equal("The paper desk", saved.Edits.Clips[0].Title);
        Assert.Contains("w3", saved.Edits.CutWordIds);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ReviewGuidanceDependsOnWhetherClaudeRunsAlone(bool claude)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var connector = new ScriptedConnector(replay["questionReplies"]!.AsArray().AsEnumerable());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", defaultMode: claude ? AgentMode.Claude : AgentMode.Propose);

        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        Assert.Contains(claude ? "likely mistakes only" : "taste calls on story and openings", connector.Requests[0].Instruction);
        var turn = session.Project.AgentThread!.Turns.Last();
        if (claude)
        {
            Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
            Assert.Equal(replay["reason"]!.GetValue<string>(), turn.Changes.Last().Check);
            Assert.DoesNotContain(turn.Changes, change => turn.ReviewState(change) == AgentReviewState.NeedsYou);
        }
        else
        {
            var waiting = Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
            Assert.Equal("Music under the whole clip?", waiting.Question.Text);
            Assert.Contains(turn.Changes, change => turn.ReviewState(change) == AgentReviewState.NeedsYou);
        }
    }

    [Fact]
    public async Task KeepAllLeavesTheFlaggedChangeOpen()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var session = new AgentChatSession(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()), FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["replies"]!.AsArray().AsEnumerable()), "fixture");
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);

        var kept = AgentTurns.KeepSafe(session.Project);
        var turn = kept.AgentThread!.Turns.Last();
        Assert.Equal([AgentReviewState.Kept, AgentReviewState.NeedsYou], turn.Changes.Select(turn.ReviewState));
        Assert.Equal(session.Project.Edits, kept.Edits);
        var undone = AgentTurns.Undo(kept, AgentTurns.PlanUndo(kept, turn.Id, turn.Changes.Last().Id));
        Assert.Equal("The paper desk", undone.Edits.Clips[0].Title);
        Assert.DoesNotContain("w3", undone.Edits.CutWordIds);
    }
}
