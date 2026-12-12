#pragma warning disable CS1591
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatQueueTests
{
    private static AgentChatScope ParseScope(JsonNode? node) =>
        node?["kind"]?.GetValue<string>() == "clip"
            ? new AgentChatScope.Clip(node["clipId"]?.GetValue<string>() ?? "")
            : new AgentChatScope.WholeProject();

    [Fact]
    public void ReplaysSharedQueueSchedulingVectors()
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/queue-cases.json"))!.AsObject();
        var maxConcurrent = vectors["maxConcurrent"]!.GetValue<int>();
        Assert.Equal(AgentChatScheduler.DefaultMaxConcurrent, maxConcurrent);

        foreach (var item in vectors["cases"]!.AsArray())
        {
            var testCase = item!.AsObject();
            var name = testCase["name"]!.GetValue<string>();
            var scheduler = new AgentChatScheduler(maxConcurrent);

            void RunStep(JsonArray actions, JsonObject expected, string label)
            {
                foreach (var rawAction in actions)
                {
                    var action = rawAction!.AsObject();
                    var op = action["op"]!.GetValue<string>();
                    var id = action["id"]!.GetValue<string>();
                    switch (op)
                    {
                        case "enqueue":
                            scheduler.Enqueue(new AgentChatScheduler.Entry(id, ParseScope(action["scope"])));
                            break;
                        case "finish":
                            scheduler.Finish(id);
                            break;
                        case "stop":
                            scheduler.Stop(id);
                            break;
                        case "remove":
                            var result = scheduler.RemoveQueued(id);
                            if (action["removed"] is { } removedNode)
                                Assert.True(result.Removed == removedNode.GetValue<bool>(), $"{name} ({label}): remove {id}");
                            break;
                        case "pause":
                            scheduler.Pause(id);
                            break;
                        case "resume":
                            scheduler.Resume(id);
                            break;
                        case "requeue":
                            scheduler.RequeueFront(id);
                            break;
                        case "close":
                            scheduler.Close();
                            break;
                        default:
                            Assert.Fail($"Unknown op {op}");
                            break;
                    }
                }

                var expectedRunning = expected["running"]!.AsArray().Select(n => n!.GetValue<string>()).ToArray();
                var expectedPaused = expected["paused"]!.AsArray().Select(n => n!.GetValue<string>()).ToArray();
                Assert.Equal(expectedRunning, scheduler.Running.Select(entry => entry.Id).ToArray());
                Assert.Equal(expectedPaused, scheduler.Paused.Select(entry => entry.Id).ToArray());

                var queued = scheduler.QueuedItems();
                var expectedQueued = expected["queued"]!.AsArray().Select(n => n!.AsObject()).ToArray();
                Assert.Equal(expectedQueued.Select(q => q["id"]!.GetValue<string>()).ToArray(), queued.Select(q => q.Entry.Id).ToArray());

                for (var i = 0; i < expectedQueued.Length; i++)
                {
                    var wanted = expectedQueued[i];
                    var actual = queued[i];
                    var actualKind = actual.Placement switch
                    {
                        AgentChatScheduler.QueuePlacement.UpNext => "upNext",
                        AgentChatScheduler.QueuePlacement.Queued => "queued",
                        _ => "unknown",
                    };
                    Assert.Equal(wanted["placement"]!.GetValue<string>(), actualKind);
                }
            }

            RunStep(testCase["actions"]!.AsArray(), testCase["expected"]!.AsObject(), "initial");
            if (testCase["then"] is JsonArray steps)
            {
                for (var i = 0; i < steps.Count; i++)
                {
                    var step = steps[i]!.AsObject();
                    RunStep(step["actions"]!.AsArray(), step["expected"]!.AsObject(), $"then[{i}]");
                }
            }
        }
    }

    [Fact]
    public void ScopesOverlapOnlyOnTheSameClipOrTheWholeProject()
    {
        Assert.True(new AgentChatScope.Clip("a").Overlaps(new AgentChatScope.Clip("a")));
        Assert.False(new AgentChatScope.Clip("a").Overlaps(new AgentChatScope.Clip("b")));
        Assert.True(new AgentChatScope.WholeProject().Overlaps(new AgentChatScope.Clip("b")));
        Assert.True(new AgentChatScope.Clip("a").Overlaps(new AgentChatScope.WholeProject()));
    }

    [Fact]
    public void ResolvesScopeFromAimStyleKitAndChange()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var clipId = project.Edits.Clips[0].Id;
        var kit = new StyleKit("kit-1", "Clean", 1, ClipStyleCatalog.Load(FixtureLoader.SharedRoot).Initial(null));

        Assert.Equal(new AgentChatScope.Clip(clipId), AgentChatScope.Resolve(new("Tighten", [], AgentAim.Clip(clipId)), project));
        Assert.Equal(new AgentChatScope.Clip(clipId), AgentChatScope.Resolve(new("Tighten", [], AgentAim.Moment(clipId, 2)), project));
        Assert.Equal(new AgentChatScope.Clip(clipId), AgentChatScope.Resolve(new("Tighten", [], AgentAim.Range(clipId, 1, 3)), project));
        // A picture mark (#111) sits on one clip, like a moment.
        Assert.Equal(new AgentChatScope.Clip(clipId),
            AgentChatScope.Resolve(new("Brighten this", [], AgentAim.Mark(clipId, 2, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)))), project));
        Assert.Equal(new AgentChatScope.WholeProject(), AgentChatScope.Resolve(new("Find clips", [], AgentAim.Clip(null)), project));
        Assert.Equal(new AgentChatScope.WholeProject(), AgentChatScope.Resolve(new("Apply kit", [], AgentAim.Clip(clipId), StyleKit: kit), project));
        Assert.Equal(new AgentChatScope.WholeProject(), AgentChatScope.Resolve(new("Cut words", [], AgentAim.Words("source", ["w1"])), project));
    }
}
