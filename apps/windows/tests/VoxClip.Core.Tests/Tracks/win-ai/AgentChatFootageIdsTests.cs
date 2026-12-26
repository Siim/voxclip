using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>A second picture never removes the first (review 2 of the finished picture, finding C), as on the Mac. Planned
/// footage ids count from 0 in every proposal, so new footage takes an id no placement in the project has: the cases in
/// shared/fixtures/agent-chat/footage-ids-cases.json.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatFootageIdsTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    public static TheoryData<string> Names()
    {
        using var cases = FixtureLoader.ReadJson("fixtures/agent-chat/footage-ids-cases.json");
        var names = new TheoryData<string>();
        foreach (var item in cases.RootElement.GetProperty("cases").EnumerateArray()) names.Add(item.GetProperty("name").GetString()!);
        return names;
    }

    private static JsonObject Propose(JsonElement effects, string clip, string key)
    {
        var keyed = new JsonArray();
        foreach (var effect in effects.EnumerateArray())
        {
            var fields = JsonNode.Parse(effect.GetRawText())!.AsObject();
            if (fields["footage"] is JsonObject footage) footage["sourceKey"] = key;
            keyed.Add(fields);
        }
        return new JsonObject
        {
            ["tool"] = "propose_timeline",
            ["args"] = new JsonObject { ["clipId"] = clip, ["reason"] = "On screen.", ["effects"] = keyed },
        };
    }

    /// <summary>One turn of <paramref name="proposals"/> on <paramref name="project"/>, then an answer; every proposal must apply.</summary>
    private static async Task<ClipProject> RunAsync(ClipProject project, JsonElement proposals, string clip, string key)
    {
        var replies = proposals.EnumerateArray()
            .Select(effects => (JsonNode?)new JsonObject { ["say"] = "Placing it.", ["calls"] = new JsonArray(Propose(effects, clip, key)), ["done"] = false })
            .Append(new JsonObject { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true }).ToArray();
        var connector = new ScriptedConnector(replies);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Show the overhead view.", [], AgentAim.Clip(clip)), Cancellation);
        var steps = session.Project.AgentThread!.Turns[^1].Steps;
        Assert.True(proposals.GetArrayLength() + 1 == connector.Requests.Count, string.Join(" | ", steps.Select(step => $"{step.Tool} {step.Ok}: {step.Digest}")));
        Assert.All(steps, step => Assert.True(step.Ok, step.Digest));
        return session.Project;
    }

    [Theory]
    [MemberData(nameof(Names))]
    public async Task NewFootageNeverTakesAPlacementsId(string name)
    {
        using var cases = FixtureLoader.ReadJson("fixtures/agent-chat/footage-ids-cases.json");
        var root = cases.RootElement;
        var test = root.GetProperty("cases").EnumerateArray().Single(item => item.GetProperty("name").GetString() == name);
        var clip = root.GetProperty("clipId").GetString()!;
        var placed = JsonNode.Parse(FixtureLoader.ReadText("fixtures/" + root.GetProperty("companionFrom").GetString()))!["placed"]!;
        var companion = placed["companion"].Deserialize<MediaReference>(JsonSerializerOptions.Web)!;
        var project = ContextDemoProject.UpgradeToV4(ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/" + root.GetProperty("project").GetString())));
        project = project with
        {
            Media = project.Media with
            {
                Source = project.Media.Source with { RecordingHash = placed["recordingHash"]!.GetValue<string>() },
                AdditionalSources = [companion],
            },
        };
        var key = placed["companion"]!["recordingHash"]!.GetValue<string>();
        if (test.GetProperty("saved").GetArrayLength() > 0)
            project = await RunAsync(project, test.GetProperty("saved"), clip, key) with { AgentThread = null };
        project = await RunAsync(project, test.GetProperty("proposals"), clip, key);
        var footage = (project.Media.Footage ?? []).Where(entry => entry.ClipId == clip).OrderBy(entry => entry.Start).ToArray();
        var expected = test.GetProperty("footage").EnumerateArray().ToArray();
        Assert.Equal(expected.Select(item => item.GetProperty("id").GetString()), footage.Select(entry => entry.Id));
        Assert.Equal(expected.Select(item => item.GetProperty("footageStart").GetDouble()), footage.Select(entry => entry.Footage.Start));
    }
}
