using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>A change inside an effect counts as that effect when the chat's summary is checked (review 2 of the finished
/// picture, finding J), as on the Mac: the cases in shared/fixtures/agent-chat/summary-effect-cases.json.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatSummaryEffectCasesTests
{
    public static TheoryData<string> Names()
    {
        using var cases = FixtureLoader.ReadJson("fixtures/agent-chat/summary-effect-cases.json");
        var names = new TheoryData<string>();
        foreach (var item in cases.RootElement.GetProperty("cases").EnumerateArray()) names.Add(item.GetProperty("name").GetString()!);
        return names;
    }

    [Theory]
    [MemberData(nameof(Names))]
    public void AChangeInsideAnEffectCountsAsThatEffect(string name)
    {
        using var cases = FixtureLoader.ReadJson("fixtures/agent-chat/summary-effect-cases.json");
        var root = cases.RootElement;
        var test = root.GetProperty("cases").EnumerateArray().Single(item => item.GetProperty("name").GetString() == name);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/" + root.GetProperty("project").GetString()));
        project = project with { ClipEffects = [.. root.GetProperty("effects").EnumerateArray().Select(effect => effect.Clone())] };
        var patches = test.GetProperty("patches").EnumerateArray()
            .Select(patch => new AgentPatch(patch.GetProperty("path").GetString()!, patch.GetProperty("before").Clone(), patch.GetProperty("after").Clone()))
            .ToArray();
        var change = new AgentChange("t1-c1", "The change", "Agent edit", AgentChangeState.Applied, patches);
        var expected = test.GetProperty("missing");
        Assert.Equal(expected.ValueKind == JsonValueKind.Null ? null : expected.GetString(),
            AgentChatMatch.Missing(test.GetProperty("summary").GetString()!, [change], [], [project]));
    }
}
