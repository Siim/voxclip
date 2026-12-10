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
}
