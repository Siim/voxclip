using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>Open Context Demo on Windows (doc/spec/agent-chat-proposals.md, "Open Context Demo"). Windows has no recorder, so point_to
/// answers that the step needs the Mac app and makes no link, and the chat hears that answer to pass on. The owner's requests come
/// from the shared replay the Mac runs (AgentChatContextDemoTests).</summary>
public sealed class AgentChatContextDemoTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    private static JsonObject Reply(string say, bool done, params JsonNode[] calls) =>
        new() { ["say"] = say, ["calls"] = new JsonArray(calls), ["done"] = done };

    [Fact]
    public async Task OpenContextDemoAnswersThatTheStepNeedsTheMacApp()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/agent-chat/tool-cases.json");
        var vector = fixture.RootElement;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(vector.GetProperty("project").GetString()!));
        var demo = vector.GetProperty("pointToContextDemo");
        var result = await HarnessTools.Call(HarnessTool.PointTo, demo.GetProperty("arguments"), project, FixtureLoader.SharedRoot, ct: Cancellation);
        var wire = JsonSerializer.SerializeToElement(result.Fields, JsonSerializerOptions.Web);
        Assert.Equal(demo.GetProperty("windows").GetString(), wire.GetProperty("needsMac").GetString());
        Assert.False(wire.TryGetProperty("label", out _));
        Assert.Null(result.Proposal);
        // An address or range belongs to Context demo alone, on both platforms.
        await Assert.ThrowsAsync<HarnessException>(() => HarnessTools.Call(HarnessTool.PointTo,
            vector.GetProperty("pointToMisplacedSeed").GetProperty("arguments"), project, FixtureLoader.SharedRoot, ct: Cancellation));
    }

    [Fact]
    public async Task TheOwnersRequestsGetNoLinkOnWindowsAndTheChatHearsItNeedsTheMac()
    {
        using var replay = FixtureLoader.ReadJson("fixtures/agent-chat/replays/context-demo.json");
        var root = replay.RootElement;
        var windowsSay = root.GetProperty("windowsSay").GetString()!;
        var cases = root.GetProperty("cases").EnumerateArray().ToList();
        Assert.Equal(4, cases.Count);
        foreach (var item in cases)
        {
            var name = item.GetProperty("name").GetString()!;
            var call = new JsonObject { ["tool"] = "point_to", ["args"] = JsonNode.Parse(item.GetProperty("args").GetRawText()) };
            var connector = new ScriptedConnector([Reply("Opening Context demo.", false, call), Reply(windowsSay, true)]);
            var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")),
                FixtureLoader.SharedRoot, connector, "fixture");
            await session.SendAsync(new(item.GetProperty("message").GetString()!, []), Cancellation);
            var turn = Assert.Single(session.Project.AgentThread!.Turns);
            Assert.True(turn.Links is null, name);
            Assert.True(connector.Requests.Count == 2, name);
            Assert.Contains(root.GetProperty("promptRule").GetString()!, connector.Requests[0].System);
            Assert.Contains("This step needs VoxClip for Mac", connector.Requests[1].Instruction);
            Assert.Equal(windowsSay, turn.Summary);
            Assert.Empty(turn.Changes);
        }
    }
}
