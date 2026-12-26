using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>Scene plan package 5 on Windows: the scene and music tools have the Mac's names and argument rules
/// (shared/fixtures/agent-chat/scene-tool-cases.json), are listed nowhere, and a well-formed call hears that graphics need the
/// Mac app. With the switch off a call to one is an unknown tool, as before.</summary>
public sealed class AgentSceneToolsTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    private sealed class ScenesScope : IDisposable
    {
        private readonly bool? before = AgentScenes.Override.Value;
        internal ScenesScope(bool on) => AgentScenes.Override.Value = on;
        public void Dispose() => AgentScenes.Override.Value = before;
    }

    private static string Sha(string text) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text)));

    /// <summary>The case's arguments with each <c>fill</c> written back: <c>letter</c> repeated <c>count</c> times at
    /// <c>pointer</c>.</summary>
    private static JsonElement Arguments(JsonElement test)
    {
        var arguments = JsonNode.Parse(test.GetProperty("arguments").GetRawText())!;
        if (test.TryGetProperty("fill", out var fills))
            foreach (var fill in fills.EnumerateArray())
            {
                var parts = fill.GetProperty("pointer").GetString()!.Split('/').Skip(1).Select(part => part.Replace("~1", "/").Replace("~0", "~")).ToArray();
                var node = arguments;
                foreach (var part in parts[..^1]) node = node is JsonArray list ? list[int.Parse(part)]! : node[part]!;
                var text = new string(fill.GetProperty("letter").GetString()![0], fill.GetProperty("count").GetInt32());
                if (node is JsonArray items) items[int.Parse(parts[^1])] = text;
                else node[parts[^1]] = text;
            }
        return JsonSerializer.SerializeToElement(arguments);
    }

    [Fact]
    public void ArgumentsFollowTheSharedCases()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/agent-chat/scene-tool-cases.json");
        var cases = fixture.RootElement.GetProperty("cases").EnumerateArray().ToArray();
        Assert.Equal(SceneToolArguments.Names.Order(StringComparer.Ordinal),
            cases.Select(test => test.GetProperty("tool").GetString()!).Distinct().Order(StringComparer.Ordinal));
        foreach (var test in cases)
        {
            var name = test.GetProperty("name").GetString()!;
            var refusal = test.TryGetProperty("refusal", out var expected) ? expected.GetString() : null;
            var error = Record.Exception(() => SceneToolArguments.Check(test.GetProperty("tool").GetString()!, Arguments(test)));
            Assert.True(refusal == error?.Message, $"{name}: {error?.Message ?? "accepted"}");
        }
    }

    /// <summary>The tools are listed nowhere on Windows: the prompt and both tool lists are the same with the switch on, and
    /// as before package 5 (the hashes were taken on the code before it).</summary>
    [Fact]
    public void TheToolsAreNeverListed()
    {
        var off = new AgentChatPrompt(FixtureLoader.SharedRoot);
        var tools = HarnessToolDefinition.AgentDefinitions(FixtureLoader.SharedRoot).ToJsonString();
        var mcp = HarnessToolDefinition.McpDefinitions(FixtureLoader.SharedRoot).ToJsonString();
        (string Name, string Text, string Before)[] pinned =
        [
            ("system", off.System, "1332b77eae9bfad8260a7fc7bc42cb7b336040718785fdec0be40dc57e910c26"),
            ("harness system", off.HarnessSystem, "e45c354d5d2207ab015e266cd3daa289ce53a2bcd462ab6400f2e1376082c326"),
            ("tools", tools, "5482e52e6b7a20730c648e3ab04f0f93c0bd1abcae4a8e36a8649ff736d0430b"),
            ("mcp", mcp, "69bde4d0995cdf79cad664a972ea53aa29081a4cb2ef5b733d90fd14cc7af475"),
        ];
        var changed = pinned.Where(item => Sha(item.Text) != item.Before).Select(item => $"{item.Name} {Sha(item.Text)}").ToArray();
        Assert.True(changed.Length == 0, string.Join("; ", changed));
        using (new ScenesScope(true))
        {
            var on = new AgentChatPrompt(FixtureLoader.SharedRoot);
            Assert.Equal(off.System, on.System);
            Assert.Equal(off.HarnessSystem, on.HarnessSystem);
            Assert.Equal(tools, HarnessToolDefinition.AgentDefinitions(FixtureLoader.SharedRoot).ToJsonString());
            Assert.Equal(mcp, HarnessToolDefinition.McpDefinitions(FixtureLoader.SharedRoot).ToJsonString());
            Assert.Equal(HarnessToolDefinition.AgentTools.Keys.Order(StringComparer.Ordinal),
                HarnessToolDefinition.AgentTools.Keys.Except(SceneToolArguments.Names).Order(StringComparer.Ordinal));
        }
        foreach (var name in SceneToolArguments.Names)
            Assert.DoesNotContain(name, off.System + off.HarnessSystem + tools + mcp);
    }

    private static JsonObject Reply(string say, bool done, params JsonNode[] calls) =>
        new() { ["say"] = say, ["calls"] = new JsonArray(calls), ["done"] = done };

    private static async Task<string> AnswerAsync(bool scenes, JsonElement test)
    {
        using var _ = new ScenesScope(scenes);
        var call = new JsonObject { ["tool"] = test.GetProperty("tool").GetString(), ["args"] = JsonNode.Parse(Arguments(test).GetRawText()) };
        var connector = new ScriptedConnector([Reply("Working on the graphics.", false, call), Reply("Done.", true)]);
        var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/scenes/v11-project.voxclip")),
            FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Put the number behind me.", []), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        return connector.Requests[1].Instruction;
    }

    /// <summary>Decision 11: a call checks its arguments as on the Mac, and a well-formed one hears that graphics need the Mac
    /// app; with the switch off every call to these names is an unknown tool.</summary>
    [Fact]
    public async Task ACallHearsThatGraphicsNeedTheMacApp()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/agent-chat/scene-tool-cases.json");
        var root = fixture.RootElement;
        var windows = root.GetProperty("windows").GetString()!;
        var cases = root.GetProperty("cases").EnumerateArray().ToArray();
        var picked = SceneToolArguments.Names.Select(name => cases.First(test => test.GetProperty("tool").GetString() == name && !test.TryGetProperty("refusal", out _)))
            .Append(cases.First(test => test.GetProperty("name").GetString() == "a parent folder")).ToArray();
        foreach (var test in picked)
        {
            var tool = test.GetProperty("tool").GetString()!;
            var expected = test.TryGetProperty("refusal", out var refusal) ? refusal.GetString()! : windows;
            Assert.Contains(AgentChatPrompt.Text(JsonValue.Create(expected)!), await AnswerAsync(true, test));
            var off = await AnswerAsync(false, test);
            Assert.Contains(AgentChatPrompt.Text(JsonValue.Create(root.GetProperty("unknownWhenOff").GetString()!.Replace("{tool}", tool))!), off);
            Assert.DoesNotContain("VoxClip for Mac", off);
        }
    }

    /// <summary>Step 3: <c>scenes</c> is a patch root by id, as on the Mac, so a project whose chat changed graphics opens here
    /// and its Undo works: a new scene is one patch with the whole entry, an edit of one value a patch on that value's path.</summary>
    [Fact]
    public void ScenesArePatchedByIdAsOnTheMac()
    {
        var text = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "scenes", "v11-project.voxclip"));
        var project = ProjectSerialization.Deserialize(text);
        var scene = JsonNode.Parse(project.Scenes[0].GetRawText())!;
        scene["variants"]!["9:16"]!["beats"]![0]!["text"] = "WE DID IT";
        var edited = project with { Scenes = [JsonSerializer.SerializeToElement(scene)] };
        Assert.Equal(["/scenes[id=scene-1]/variants/9:16/beats[id=intro]/text"],
            AgentTurns.Change(project, edited, "c1", "Graphics: 2 moments", "Agent edit")!.Patch.Select(patch => patch.Path));
        Assert.Equal(["/scenes[id=scene-1]"],
            AgentTurns.Change(project with { Scenes = [] }, project, "c2", "Graphics: 2 moments", "Agent edit")!.Patch.Select(patch => patch.Path));

        // A Mac row that changed a scene's word: the project loads and Undo gives the word back.
        var document = JsonNode.Parse(text)!;
        document["agentThread"]!["turns"]![0]!["changes"]!.AsArray().Add(JsonNode.Parse("""
            {"id": "graphics", "label": "Graphics: 2 moments", "undoName": "Agent edit", "state": "applied", "clipId": "clip-main", "version": 1,
             "patch": [{"path": "/scenes[id=scene-1]/variants/9:16/beats[id=intro]/text", "before": "WE DID IT", "after": "WE MADE IT"}]}
            """));
        var withRow = ProjectSerialization.Deserialize(document.ToJsonString());
        var undone = AgentTurns.Undo(withRow, AgentTurns.PlanUndo(withRow, "t1", "graphics"), confirmed: true);
        Assert.Equal("WE DID IT", undone.Scenes[0].GetProperty("variants").GetProperty("9:16").GetProperty("beats")[0].GetProperty("text").GetString());
    }

    /// <summary>The lead's review of the scene engine: removing a clip by hand takes its graphics in the same step, so the hand
    /// edit's event carries both and Undo beside it brings both back, as on the Mac. The graphics a chat row wrote are watched;
    /// the clip comes with them.</summary>
    [Fact]
    public void AClipRemovedByHandComesBackWithItsGraphics()
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "scenes", "v11-project.voxclip")));
        var change = AgentTurns.Change(project with { Scenes = [] }, project, "graphics", "Graphics: 2 moments", "Agent edit")!;
        var thread = project.AgentThread!;
        var before = project with { AgentThread = thread with { Turns = [thread.Turns[0] with { Changes = [.. thread.Turns[0].Changes, change] }] } };
        // The editor's removal: the clip, and with it everything of the clip's own, its scene too.
        var removed = EditingProject.Clean(before with
        {
            Edits = before.Edits with { Clips = before.Edits.Clips.Where(clip => clip.Id != "clip-main").ToArray(), ActiveClipId = "clip-two" },
        }, []);
        Assert.Empty(removed.Scenes);
        var logged = AgentTurns.LogHandEdit(before, removed, "Remove clip", "clip-main", new DateTimeOffset(2027, 1, 1, 0, 0, 0, TimeSpan.Zero));
        var turn = logged.AgentThread!.Turns[0];
        var index = turn.Events.Count - 1;
        var hand = turn.Events[index];
        Assert.Equal(AgentEventKind.Hand, hand.Kind);
        Assert.Contains("/edits/clips[id=clip-main]", hand.Patch!.Select(patch => patch.Path));
        Assert.Contains("/scenes[id=scene-1]", hand.Patch!.Select(patch => patch.Path));
        var undone = AgentTurns.UndoHandEdit(logged, turn.Id, index, hand);
        Assert.Equal(before.Edits.Clips.Select(clip => clip.Id), undone.Edits.Clips.Select(clip => clip.Id));
        Assert.Equal(before.Scenes.Count, undone.Scenes.Count);
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(before.Scenes[0].GetRawText()), JsonNode.Parse(undone.Scenes[0].GetRawText())));
    }

    /// <summary>Review 5, cause 4 (finding 4), as on the Mac: a clip removed by hand is logged with everything the same edit
    /// removed because it belonged to the clip, so Undo beside it brings back the clip's music, effects, controls and motion
    /// with its graphics.</summary>
    [Fact]
    public void AClipRemovedByHandComesBackWithEverythingOfItsOwn()
    {
        var document = JsonNode.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "scenes", "v11-project.voxclip")))!;
        var projectId = document["id"]!.GetValue<string>();
        document["music"] = JsonNode.Parse($$"""
            [{"id": "music-track", "clipId": "clip-main", "asset": {"file": "{{projectId}}/music-test.wav", "sha256": "{{new string('b', 64)}}",
              "durationSeconds": 30}, "source": "file", "title": "Test track", "creator": null, "license": "own", "attribution": null,
              "sourceUrl": null, "prompt": null, "gainDb": -20, "ducking": true, "fadeInSeconds": 0.5, "fadeOutSeconds": 0, "startOffsetSeconds": 0}]
            """);
        document["clipControls"] = JsonNode.Parse("""
            [{"clipId": "clip-main", "speed": 1, "shape": null, "look": "original", "gainDb": -3, "fadeInSeconds": 0, "fadeOutSeconds": 0,
              "muteSource": false, "flipHorizontal": false, "rotationDegrees": 0}]
            """);
        document["motionCues"] = JsonNode.Parse("""
            [{"id": "cue-main", "clipID": "clip-main", "sourceStart": 3, "sourceEnd": 4, "keyframes": [
              {"progress": 0, "scale": 1, "anchorX": 0.5, "anchorY": 0.5}, {"progress": 1, "scale": 1.1, "anchorX": 0.5, "anchorY": 0.5}]}]
            """);
        var project = ProjectSerialization.Deserialize(document.ToJsonString());
        Assert.Single(project.Music);
        Assert.Single(project.ClipControls);
        Assert.Single(project.MotionCues);
        Assert.Contains(project.ClipEffects, effect => effect.GetProperty("clipId").GetString() == "clip-main");
        var change = AgentTurns.Change(project with { Scenes = [] }, project, "graphics", "Graphics: 2 moments", "Agent edit")!;
        var thread = project.AgentThread!;
        var before = project with { AgentThread = thread with { Turns = [thread.Turns[0] with { Changes = [.. thread.Turns[0].Changes, change] }] } };
        var removed = EditingProject.Clean(before with
        {
            Edits = before.Edits with { Clips = before.Edits.Clips.Where(clip => clip.Id != "clip-main").ToArray(), ActiveClipId = "clip-two" },
        }, []);
        Assert.Empty(removed.Music);
        Assert.Empty(removed.ClipControls);
        Assert.Empty(removed.MotionCues);
        var logged = AgentTurns.LogHandEdit(before, removed, "Remove clip", "clip-main", new DateTimeOffset(2027, 1, 1, 0, 0, 0, TimeSpan.Zero));
        var turn = logged.AgentThread!.Turns[0];
        var index = turn.Events.Count - 1;
        var undone = AgentTurns.UndoHandEdit(logged, turn.Id, index, turn.Events[index]);
        var wanted = JsonNode.Parse(ProjectSerialization.Serialize(before))!;
        var got = JsonNode.Parse(ProjectSerialization.Serialize(undone))!;
        foreach (var key in new[] { "music", "clipEffects", "clipControls", "motionCues", "scenes" })
            Assert.True(JsonNode.DeepEquals(wanted[key], got[key]), key);
        Assert.Equal(before.Scenes.Count, undone.Scenes.Count);
    }

    /// <summary>Review 5, cause 4 (finding 11), as on the Mac: a page's files and layers and the data drawn with them go
    /// together. Undo of the script takes the text written on it along, as dependent rows do, and Redo of that text waits
    /// for its script.</summary>
    [Fact]
    public void APagesScriptAndTheDataWrittenOnItUndoAndRedoTogether()
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "scenes", "v11-project.voxclip")));
        static Project Edit(Project project, Action<JsonNode> edit)
        {
            var scene = JsonNode.Parse(project.Scenes[0].GetRawText())!;
            edit(scene);
            return project with { Scenes = [JsonSerializer.SerializeToElement(scene)] };
        }
        var scripted = Edit(project, scene => scene["asset"] = new string('c', 64));
        var texted = Edit(scripted, scene => scene["variants"]!["9:16"]!["beats"]![0]!["text"] = "WE DID IT");
        var page = AgentTurns.Change(project with { Scenes = [] }, project, "page", "Graphics: 2 moments", "Agent edit")!;
        var script = AgentTurns.Change(project, scripted, "script", "Graphics: 2 moments", "Agent edit")!;
        var text = AgentTurns.Change(scripted, texted, "text", "Graphics: 2 moments", "Agent edit")!;
        var thread = texted.AgentThread!;
        var written = texted with { AgentThread = thread with { Turns = [thread.Turns[0] with { Changes = [.. thread.Turns[0].Changes, page, script, text] }] } };
        var plan = AgentTurns.PlanUndo(written, "t1", "script");
        Assert.Equal(["text"], plan.Dependants.Select(dependant => dependant.ChangeId));
        var undone = AgentTurns.Undo(written, plan, confirmed: true, at: new DateTimeOffset(2027, 1, 1, 0, 0, 0, TimeSpan.Zero));
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(project.Scenes[0].GetRawText()), JsonNode.Parse(undone.Scenes[0].GetRawText())));
        Assert.Equal(AgentTurnError.Unavailable, Assert.Throws<AgentTurnException>(() => AgentTurns.Redo(undone, "t1", "text")).Error);
        var redone = AgentTurns.Redo(AgentTurns.Redo(undone, "t1", "script"), "t1", "text");
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(texted.Scenes[0].GetRawText()), JsonNode.Parse(redone.Scenes[0].GetRawText())));
        Assert.Equal(["script", "text"], AgentTurns.PlanUndo(written, "t1", "page").Dependants.Select(dependant => dependant.ChangeId));
    }
}
