using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>Open Context Demo on Windows (doc/spec/agent-chat-proposals.md, "Open Context Demo"). Windows has no recorder, so point_to
/// answers that the step needs the Mac app and makes no link.</summary>
public sealed class AgentChatContextDemoTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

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
}
