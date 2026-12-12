using System.Globalization;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>The whole-project freshness hash (#114 round 7) replays the shared vector: the Mac hashes the same canonical
/// text.</summary>
public sealed class AgentChatFreshnessTests
{
    [Fact]
    public void BothCoresHashTheSameCanonicalProject()
    {
        var vector = JsonNode.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "freshness-cases.json")))!;
        Assert.Equal(vector["stamps"]!.AsArray().Select(item => item!.GetValue<string>()).Order(StringComparer.Ordinal), ProjectFreshness.SaveStamps.Order(StringComparer.Ordinal));
        Assert.Equal(vector["pausedTurnKeeps"]!.AsArray().Select(item => item!.GetValue<string>()).Order(StringComparer.Ordinal), ProjectFreshness.PausedTurnKeeps.Order(StringComparer.Ordinal));
        Assert.Equal(vector["unordered"]!.AsArray().Select(path => string.Join("/", path!.AsArray().Select(key => key!.GetValue<string>()))).ToHashSet(), ProjectFreshness.Unordered);
        var paused = vector["pausedTurn"]!.GetValue<string>();
        var cases = vector["cases"]!.AsArray();
        Assert.True(cases.Count >= 10);
        foreach (var entry in cases)
        {
            var document = vector["project"]!.DeepClone();
            JsonNode Parent(string[] keys) => keys[..^1].Aggregate(document, (node, key) =>
                node is JsonArray array ? array[int.Parse(key, CultureInfo.InvariantCulture)]! : node[key]!);
            foreach (var pointer in entry!["remove"]!.AsArray().Select(item => item!.GetValue<string>()))
            {
                var keys = pointer.Split('/')[1..];
                if (Parent(keys) is JsonArray items) items.RemoveAt(int.Parse(keys[^1], CultureInfo.InvariantCulture));
                else Parent(keys).AsObject().Remove(keys[^1]);
            }
            foreach (var (pointer, value) in entry["set"]!.AsObject())
            {
                var keys = pointer.Split('/')[1..];
                var parent = Parent(keys);
                if (parent is JsonArray items)
                {
                    var index = int.Parse(keys[^1], CultureInfo.InvariantCulture);
                    if (index == items.Count) items.Add(value!.DeepClone()); else items[index] = value!.DeepClone();
                }
                else parent[keys[^1]] = value!.DeepClone();
            }
            var project = ProjectSerialization.Deserialize(document.ToJsonString());
            Assert.True(entry["digest"]!.GetValue<string>() == ProjectFreshness.Digest(project, paused), entry["name"]!.GetValue<string>());
        }
    }

    /// <summary>A restored snapshot never brings back a live turn: a running turn is stopped unless a session still runs it.</summary>
    [Fact]
    public void ARestoredSnapshotKeepsOnlyTheLiveTurnRunning()
    {
        var vector = JsonNode.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "freshness-cases.json")))!;
        var project = ProjectSerialization.Deserialize(vector["project"]!.ToJsonString());
        var thread = project.AgentThread!;
        var twoRunning = project with { AgentThread = thread with { Turns = [thread.Turns[0] with { State = VoxClip.Core.Domain.Editing.AgentTurnState.Running }, thread.Turns[1]] } };
        Assert.Equal([VoxClip.Core.Domain.Editing.AgentTurnState.Stopped, VoxClip.Core.Domain.Editing.AgentTurnState.Running],
            VoxClip.Core.Domain.Editing.AgentTurns.RecoveringAfterRelaunch(twoRunning, "t2").AgentThread!.Turns.Select(turn => turn.State));
        Assert.All(VoxClip.Core.Domain.Editing.AgentTurns.RecoveringAfterRelaunch(twoRunning).AgentThread!.Turns,
            turn => Assert.Equal(VoxClip.Core.Domain.Editing.AgentTurnState.Stopped, turn.State));
    }

    [Theory]
    [InlineData(0.0, "0")]
    [InlineData(9437184.0, "9437184")]
    [InlineData(2.125, "2.125e0")]
    [InlineData(1234.5, "1.2345e3")]
    [InlineData(0.0001, "1e-4")]
    [InlineData(1e-7, "1e-7")]
    [InlineData(-1.5e300, "-1.5e300")]
    [InlineData(1e16, "1e16")]
    public void NumbersTakeOneShortestForm(double value, string expected) => Assert.Equal(expected, ProjectFreshness.CanonicalNumber(value));
}
