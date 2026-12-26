using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>A revision of a whole waiting turn takes its old title away (review 2 of the finished picture, finding D), as
/// on the Mac: without an aimed change the turn's inverse is the basis. Keep leaves only the new title and Undo brings back
/// the state before the turn: the cases in shared/fixtures/agent-chat/whole-turn-revision-cases.json.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatWholeTurnRevisionTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    public static TheoryData<string> Names()
    {
        using var cases = FixtureLoader.ReadJson("fixtures/agent-chat/whole-turn-revision-cases.json");
        var names = new TheoryData<string>();
        foreach (var item in cases.RootElement.GetProperty("cases").EnumerateArray()) names.Add(item.GetProperty("name").GetString()!);
        return names;
    }

    private static JsonObject Reply(JsonElement effects, string clip, string? revises = null)
    {
        var args = new JsonObject { ["clipId"] = clip, ["reason"] = "On screen.", ["effects"] = JsonNode.Parse(effects.GetRawText()) };
        if (revises is not null) args["revises"] = revises;
        return new JsonObject
        {
            ["say"] = "Placing it.", ["done"] = false,
            ["calls"] = new JsonArray(new JsonObject { ["tool"] = "propose_timeline", ["args"] = args }),
        };
    }

    private static JsonObject Done() => new() { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true };

    private static string?[] Titles(ClipProject project, string clip) => project.ClipEffects
        .Where(effect => effect.GetProperty("clipId").GetString() == clip && effect.GetProperty("kind").GetString() == "title")
        .OrderBy(effect => effect.GetProperty("start").GetDouble())
        .Select(effect => effect.TryGetProperty("text", out var text) ? text.GetString() : null).ToArray();

    private static async Task<ClipProject> SendAsync(ClipProject project, JsonObject[] replies, string clip, string text)
    {
        var connector = new ScriptedConnector(replies.Cast<JsonNode?>());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new(text, [], AgentAim.Clip(clip)), Cancellation);
        var steps = session.Project.AgentThread!.Turns[^1].Steps;
        Assert.True(replies.Length == connector.Requests.Count, string.Join(" | ", steps.Select(step => $"{step.Tool} {step.Ok}: {step.Digest}")));
        Assert.All(steps, step => Assert.True(step.Ok, step.Digest));
        return session.Project;
    }

    [Theory]
    [MemberData(nameof(Names))]
    public async Task AWholeTurnRevisionTakesTheOldTitleAway(string name)
    {
        using var cases = FixtureLoader.ReadJson("fixtures/agent-chat/whole-turn-revision-cases.json");
        var root = cases.RootElement;
        var test = root.GetProperty("cases").EnumerateArray().Single(item => item.GetProperty("name").GetString() == name);
        var clip = root.GetProperty("clipId").GetString()!;
        var start = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/" + root.GetProperty("project").GetString()));
        var first = await SendAsync(start, [Reply(test.GetProperty("first"), clip), Done()], clip, "Put a title on.");
        var turn = first.AgentThread!.Turns[^1];
        Assert.True(turn.IsPending);
        var revised = await SendAsync(first, [Reply(test.GetProperty("revision"), clip, turn.Id), Done()], clip, "Make the title say Final.");
        static string?[] Expected(JsonElement list) => list.EnumerateArray().Select(item => item.GetString()).ToArray();
        Assert.Equal(Expected(test.GetProperty("proposed")), Titles(revised, clip));
        Assert.Equal(Expected(test.GetProperty("kept")), Titles(AgentTurns.Keep(revised, turn.Id), clip));
        var undone = AgentTurns.Undo(revised, AgentTurns.PlanUndo(revised, turn.Id));
        Assert.Equal(Expected(test.GetProperty("undone")), Titles(undone, clip));
        Assert.Equal(start.ClipEffects.Select(effect => effect.GetRawText()), undone.ClipEffects.Select(effect => effect.GetRawText()));
    }
}
