using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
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

    [Fact]
    public async Task TheOwnersFollowUpsGetNoLinkOnWindowsEither()
    {
        using var replay = FixtureLoader.ReadJson("fixtures/agent-chat/replays/context-demo.json");
        var windowsSay = replay.RootElement.GetProperty("windowsSay").GetString()!;
        var conversations = replay.RootElement.GetProperty("conversations").EnumerateArray().ToList();
        Assert.Equal(2, conversations.Count);
        foreach (var conversation in conversations)
        {
            var replies = new List<JsonNode>();
            var turns = conversation.GetProperty("turns").EnumerateArray().ToList();
            foreach (var turn in turns)
            {
                if (turn.TryGetProperty("args", out var args))
                {
                    replies.Add(Reply("Opening Context demo.", false,
                        new JsonObject { ["tool"] = "point_to", ["args"] = JsonNode.Parse(args.GetRawText()) }));
                    replies.Add(Reply(windowsSay, true));
                }
                else replies.Add(Reply(turn.GetProperty("say").GetString()!, true));
            }
            var connector = new ScriptedConnector(replies);
            var session = new AgentChatSession(ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")),
                FixtureLoader.SharedRoot, connector, "fixture");
            foreach (var turn in turns)
            {
                var sent = connector.Requests.Count;
                await session.SendAsync(new(turn.GetProperty("message").GetString()!, []), Cancellation);
                var saved = session.Project.AgentThread!.Turns[^1];
                Assert.Null(saved.Links);
                if (turn.TryGetProperty("args", out _))
                {
                    Assert.Equal(sent + 2, connector.Requests.Count);
                    Assert.Contains("This step needs VoxClip for Mac", connector.Requests[^1].Instruction);
                    Assert.Equal(windowsSay, saved.Summary);
                }
            }
        }
    }

    [Fact]
    public void CreatorAddressesFollowTheSharedVectorsAndOutliveTheHistoryWindow()
    {
        using var vectors = FixtureLoader.ReadJson("fixtures/agent-chat/creator-addresses.json");
        foreach (var item in vectors.RootElement.GetProperty("texts").EnumerateArray())
            Assert.Equal(item.GetProperty("addresses").EnumerateArray().Select(address => address.GetString()!),
                ContextDemoChatLink.Addresses(item.GetProperty("text").GetString()!));
        var history = vectors.RootElement.GetProperty("history");
        int count = history.GetProperty("turns").GetInt32(), window = history.GetProperty("window").GetInt32();
        int creator = history.GetProperty("creatorTurn").GetInt32(), run = history.GetProperty("runTurn").GetInt32(),
            summary = history.GetProperty("summaryTurn").GetInt32(), answer = history.GetProperty("answerTurn").GetInt32();
        string Text(int number) => number == creator ? history.GetProperty("creatorText").GetString()! : number == run ? history.GetProperty("runText").GetString()!
            : number == answer ? history.GetProperty("answerText").GetString()! : $"Turn {number}";
        // Every turn but the answer button's was typed in the composer; a run row's text is its title.
        var turns = Enumerable.Range(1, count).Select(number => new AgentTurn($"t{number}", number == run ? AgentTurnKind.Run : AgentTurnKind.Agent,
            DateTimeOffset.FromUnixTimeSeconds(number), new(Text(number), []) { WrittenByCreator = number != answer },
            "claude-code", "default", number == summary ? history.GetProperty("summaryText").GetString()! : "Done.", [], AgentTurnState.Kept, [], [], [])).ToArray();
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var session = new AgentChatSession(project with { AgentThread = new("thread", AgentMode.Propose, turns) }, FixtureLoader.SharedRoot,
            new ScriptedConnector(Array.Empty<JsonNode?>()), "fixture");
        var thread = session.History("current");
        Assert.Equal(window + 1, thread.Count);
        var carried = Assert.IsType<JsonObject>(thread[0]);
        Assert.Equal(history.GetProperty("address").GetString(), Assert.Single(carried["creatorAddresses"]!.AsArray())!.GetValue<string>());
        Assert.Equal($"t{count - window + 1}", thread[1]!["id"]!.GetValue<string>());
        var shortSession = new AgentChatSession(project with { AgentThread = new("thread", AgentMode.Propose, turns.Take(5).ToArray()) },
            FixtureLoader.SharedRoot, new ScriptedConnector(Array.Empty<JsonNode?>()), "fixture");
        Assert.All(shortSession.History("current"), row => Assert.False(row!.AsObject().ContainsKey("creatorAddresses")));
        // Read back from the file, no request can be told apart from an answer button's, so nothing is carried.
        var reloaded = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project with { AgentThread = new("thread", AgentMode.Propose, turns) }));
        var reopened = new AgentChatSession(reloaded, FixtureLoader.SharedRoot, new ScriptedConnector(Array.Empty<JsonNode?>()), "fixture");
        Assert.Equal(window, reopened.History("current").Count);
    }

    [Fact]
    public void ASavedMacLinkSaysItNeedsTheMacInsteadOfADeadButton()
    {
        // Review 2c, finding 8: Windows can't follow Open Context Demo, so the chat shows the existing words in its place.
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/agent-chat/v10-project.voxclip"));
        var links = project.AgentThread!.Turns[0].Links!;
        Assert.Equal(ContextDemoChatLink.NeedsMacText, ContextDemoChatLink.NeedsMac(links[1]));
        Assert.Null(ContextDemoChatLink.NeedsMac(links[0]));
        // The Mac's link stays in the file as it was.
        Assert.Equal(links[1], ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project)).AgentThread!.Turns[0].Links![1]);
    }

    [Fact]
    public void TheWindowsAppNamesNoCoreTypeThatIsInternal()
    {
        // Review 3c: the app is its own assembly and sees only Core's public types, and only the hosted Windows job compiles it, so a
        // call into the internal HarnessChatTools broke the build while every Core test passed. Its sources may name no internal type.
        var core = typeof(ContextDemoChatLink).Assembly;
        var app = Path.Combine(Path.GetDirectoryName(FixtureLoader.SharedRoot)!, "apps", "windows", "src", "VoxClip.WinUI");
        var name = Regex.Match(File.ReadAllText(Path.Combine(app, "VoxClip.App.csproj")), "<AssemblyName>([^<]+)</AssemblyName>").Groups[1].Value;
        Assert.Equal("VoxClip", name);
        Assert.DoesNotContain(core.GetCustomAttributes<InternalsVisibleToAttribute>(), grant => grant.AssemblyName.Split(',')[0] == name);
        string[] generated = [$"{Path.DirectorySeparatorChar}bin{Path.DirectorySeparatorChar}", $"{Path.DirectorySeparatorChar}obj{Path.DirectorySeparatorChar}"];
        var sources = Directory.EnumerateFiles(app, "*.cs", SearchOption.AllDirectories)
            .Where(path => !generated.Any(part => path.Contains(part, StringComparison.Ordinal))).Select(File.ReadAllText).ToArray();
        Assert.NotEmpty(sources);
        // A type of the app's own with the same name is the app's.
        var own = sources.SelectMany(text => Regex.Matches(text, @"\b(?:class|record|struct|enum|interface)\s+([A-Z]\w*)"))
            .Select(match => match.Groups[1].Value).ToHashSet(StringComparer.Ordinal);
        var hidden = core.GetTypes().Where(type => !type.IsNested && !type.IsPublic).Select(type => type.Name.Split('`')[0])
            .Where(type => Regex.IsMatch(type, @"^[A-Z]\w*$") && !own.Contains(type)).ToHashSet(StringComparer.Ordinal);
        Assert.Contains("HarnessChatTools", hidden);
        Assert.Empty(hidden.Where(type => sources.Any(text => Regex.IsMatch(text, $@"\b{type}\b"))).Order(StringComparer.Ordinal));
        Assert.True(typeof(ContextDemoChatLink).IsPublic);
    }

    [Fact]
    public async Task AStillFromARecordingInTheProjectStaysAScreenshotOnWindowsToo()
    {
        // Review 2c, finding 12: the Context demo rule covers only pages, windows and the creator's own image files.
        using var replay = FixtureLoader.ReadJson("fixtures/agent-chat/replays/context-demo.json");
        var root = replay.RootElement;
        var still = root.GetProperty("still");
        var placed = JsonNode.Parse(FixtureLoader.ReadText("fixtures/" + still.GetProperty("companionFrom").GetString()))!["placed"]!;
        var connector = new ScriptedConnector([Reply("Adding the still.", false, JsonNode.Parse(still.GetProperty("call").GetRawText())!),
            Reply(still.GetProperty("say").GetString()!, true)]);
        var project = ContextDemoProject.UpgradeToV4(ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")));
        project = project with
        {
            Edits = project.Edits with { Clips = [.. project.Edits.Clips.Select(clip => clip with { Selected = clip.Id == root.GetProperty("shortClipId").GetString() })] },
            Media = project.Media with
            {
                Source = project.Media.Source with { RecordingHash = placed["recordingHash"]!.GetValue<string>() },
                AdditionalSources = [placed["companion"].Deserialize<MediaReference>(JsonSerializerOptions.Web)!],
            },
        };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new(still.GetProperty("message").GetString()!, []), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(root.GetProperty("stillRule").GetString()!, connector.Requests[0].System);
        Assert.DoesNotContain(root.GetProperty("oldRule").GetString()!, connector.Requests[0].System);
        var turn = session.Project.AgentThread!.Turns[^1];
        Assert.Null(turn.Links);
        Assert.Equal(still.GetProperty("say").GetString(), turn.Summary);
        var entry = Assert.Single(session.Project.Media.Footage ?? []);
        Assert.Equal("screenshot", entry.Kind);
        Assert.Equal(placed["companion"]!["recordingHash"]!.GetValue<string>(), entry.Footage.SourceKey);
        Assert.Equal(still.GetProperty("footageStart").GetDouble(), entry.Footage.Start);
    }
}
