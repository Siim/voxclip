using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;
using static VoxClip.Core.Tests.Tracks.WinAi.AiTestSupport;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatConsentTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    [Theory]
    [InlineData(ConnectorId.OpenAI)]
    [InlineData(ConnectorId.Anthropic)]
    [InlineData(ConnectorId.ClaudeCode)]
    public async Task KeySendsAskOncePerThreadAndConnector(ConnectorId id)
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var done = new JsonObject { ["say"] = "Ready", ["done"] = true, ["calls"] = new JsonArray() };
        var connector = new ScriptedConnector(new JsonNode?[] { done, done }, id, authMethod: "api_key");
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", estimatedUSD: (0.02m, 0.06m));
        await session.SendAsync(new("Look at this clip", []), Cancellation);

        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Assert.Equal("agentChat", approval.Action);
        Assert.Equal(id, approval.Connector);
        Assert.Equal((0.02m, 0.06m), approval.EstimatedUSD);
        Assert.Empty(connector.Requests);
        // The waiting request is saved as queued (nothing sent) so closing the chat keeps it for Resume.
        var waiting = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal(AgentTurnState.Queued, waiting.State);
        Assert.Equal("Look at this clip", waiting.Request.Text);

        await session.RespondAsync(approval, allow: true, Cancellation);
        await session.SendAsync(new("Look again", []), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.All(connector.Requests, request =>
        {
            Assert.Equal(LlmFeature.AgentChat, request.Feature);
            Assert.True(request.AgentChatKeyApproved);
        });
        var arguments = connector.Requests[0].Schema["properties"]!["calls"]!["items"]!["properties"]!["args"]!;
        Assert.False(arguments["additionalProperties"]!.GetValue<bool>());
        Assert.Equal("json", Assert.Single(arguments["required"]!.AsArray())!.GetValue<string>());
        Assert.Equal(2, session.Project.AgentThread!.Turns.Count);

        var otherConnector = new ScriptedConnector(new JsonNode?[] { }, id == ConnectorId.OpenAI ? ConnectorId.Anthropic : ConnectorId.OpenAI);
        var switched = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, otherConnector, "fixture");
        await switched.SendAsync(new("Use a different connector", []), Cancellation);
        Assert.Equal(otherConnector.Id, Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(switched.Status).Approval.Connector);
        Assert.Empty(otherConnector.Requests);

        session.UpdateProject(session.Project with { AgentThread = new("fresh-thread", AgentMode.Propose, []) });
        await session.SendAsync(new("Start again", []), Cancellation);
        var newApproval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Assert.Equal("fresh-thread", newApproval.ThreadId);
        Assert.Equal(2, connector.Requests.Count);
    }

    [Theory]
    [InlineData(ConnectorId.Anthropic)]
    [InlineData(ConnectorId.OpenAI)]
    public async Task HttpRejectsUnapprovedAgentChatBeforeSending(ConnectorId id)
    {
        using var handler = new StubHttp((_, _, _) => Task.FromResult(Response(200, Completion(id))));
        using var http = new HttpClient(handler, disposeHandler: false);
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(), new Redactor());
        var request = Request(id) with { Feature = LlmFeature.AgentChat };

        var blocked = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(request, "default", Cancellation));
        Assert.Equal(LlmErrorKind.Unavailable, blocked.Error.Kind);
        Assert.Contains("before sending an agent chat request", blocked.Error.Reason);
        Assert.Empty(handler.Requests);

        await connector.SendAsync(request with { AgentChatKeyApproved = true }, "default", Cancellation);
        Assert.Single(handler.Requests);
    }

    [Theory]
    [InlineData(ConnectorId.Ollama, "http://127.0.0.1:11434")]
    [InlineData(ConnectorId.Ollama, "http://localhost:11434")]
    [InlineData(ConnectorId.LmStudio, "http://[::1]:1234")]
    [InlineData(ConnectorId.LmStudio, "http://localhost:1234")]
    public async Task OrdinaryChatToAReadyLoopbackModelSendsWithoutKeyApproval(ConnectorId id, string baseUrl)
    {
        const string say = "Trimmed the opening pause.";
        var reply = new JsonObject { ["say"] = say, ["calls"] = new JsonArray(), ["done"] = true }.ToJsonString();
        using var handler = new StubHttp((request, _, _) => Task.FromResult(LocalServer(id, request.RequestUri!.AbsolutePath, reply)));
        using var http = new HttpClient(handler, disposeHandler: false);
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), baseUrl: baseUrl);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "local-chat");

        await session.SendAsync(new("Tighten the opening", []), Cancellation);

        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        var turn = session.Project.AgentThread!.Turns[^1];
        Assert.Equal(AgentTurnState.Kept, turn.State);
        Assert.Contains(say, turn.Summary);
        Assert.False(session.IsApproved(new AgentChatBinding(id, "local-chat", BaseUrl: baseUrl)));
        Assert.Null(session.NeededApproval);
        var chat = new Uri(handler.Requests[^1].Url);
        Assert.Equal(new Uri(baseUrl).Host, chat.Host);
        Assert.EndsWith(id == ConnectorId.Ollama ? "/api/chat" : "/chat/completions", chat.AbsolutePath);
    }

    [Theory]
    [InlineData(ConnectorId.Ollama, "")]
    [InlineData(ConnectorId.LmStudio, " ")]
    public async Task ReadyLocalServerWithNoSelectedModelRefusesBeforeAnyChatRequest(ConnectorId id, string model)
    {
        using var handler = new StubHttp((request, _, _) => Task.FromResult(LocalServer(id, request.RequestUri!.AbsolutePath, "{}")));
        using var http = new HttpClient(handler, disposeHandler: false);
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor());
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, model);

        await session.SendAsync(new("Tighten the opening", []), Cancellation);

        Assert.IsType<ConnectorStatus.NoModels>(Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(session.Status).Availability);
        Assert.Empty(session.Project.AgentThread?.Turns ?? []);
        Assert.NotEmpty(handler.Requests);
        Assert.DoesNotContain(handler.Requests, request => new Uri(request.Url).AbsolutePath.Contains("chat", StringComparison.Ordinal));
        Assert.IsType<ConnectorStatus.NoModels>(AgentChatSession.ChatAvailability(new ConnectorStatus.Ready(), id, model));
        Assert.IsType<ConnectorStatus.Ready>(AgentChatSession.ChatAvailability(new ConnectorStatus.Ready(), id, "local-chat"));
        Assert.IsType<ConnectorStatus.NotRunning>(AgentChatSession.ChatAvailability(new ConnectorStatus.NotRunning("http://127.0.0.1:1234"), id, model));
    }

    [Theory]
    [InlineData(ConnectorId.Ollama, "http://localhost.example.com:11434")]
    [InlineData(ConnectorId.LmStudio, "http://192.168.1.20:1234")]
    public async Task LookAlikeLocalHostStaysAnInvalidServerAddress(ConnectorId id, string baseUrl)
    {
        using var handler = new StubHttp((_, _, _) => throw new InvalidOperationException("An invalid server address must not be called."));
        using var http = new HttpClient(handler, disposeHandler: false);
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), baseUrl: baseUrl);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "local-chat");

        await session.SendAsync(new("Tighten the opening", []), Cancellation);

        var status = Assert.IsType<ConnectorStatus.Unavailable>(Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(session.Status).Availability);
        Assert.Contains("server address in Settings isn't valid", status.Reason);
        var direct = await Assert.ThrowsAsync<LlmException>(() =>
            connector.SendAsync(Request(id) with { Feature = LlmFeature.AgentChat }, "local-chat", Cancellation));
        Assert.Equal(LlmErrorKind.Unavailable, direct.Error.Kind);
        Assert.Empty(handler.Requests);
    }

    /// <summary>A ready local server with one listed chat model, answered by path.</summary>
    private static HttpResponseMessage LocalServer(ConnectorId id, string path, string reply) => path switch
    {
        "/api/version" => Response(200, "{\"version\":\"test\"}"),
        "/api/tags" => Response(200, "{\"models\":[{\"name\":\"local-chat\"}]}"),
        "/api/show" => Response(200, "{\"model_info\":{\"gemma4.context_length\":32768},\"capabilities\":[\"completion\"]}"),
        "/v1/models" => Response(200, "{\"data\":[{\"id\":\"local-chat\"}]}"),
        _ when path.StartsWith("/api/v0/models/", StringComparison.Ordinal) =>
            Response(200, "{\"state\":\"loaded\",\"loaded_context_length\":32768,\"max_context_length\":65536}"),
        "/api/chat" or "/v1/chat/completions" => Response(200, Completion(id, reply)),
        _ => throw new InvalidOperationException($"Unexpected local server path {path}.")
    };

    [Theory]
    [InlineData(ConnectorId.ClaudeCode)]
    [InlineData(ConnectorId.Codex)]
    public async Task CliRejectsUnapprovedAgentChatBeforeLaunchingGeneration(ConnectorId id)
    {
        var catalog = Catalog();
        using var processes = new FixtureProcessRunner(id, catalog, new());
        processes.Override = command => command.Arguments.Contains("auth")
            ? new(0, "{\"loggedIn\":true,\"authMethod\":\"api_key\"}", "", TimeSpan.Zero, false)
            : command.Arguments.Contains("login") ? new(0, "Logged in using an API key", "", TimeSpan.Zero, false) : null;
        using var network = new StubHttp((_, _, _) => throw new InvalidOperationException("CLI test must not use HTTP."));
        using var http = new HttpClient(network, disposeHandler: false);
        var connector = new LlmConnector(id, catalog, http, new MemoryKeys(null), new Redactor(),
            processes: processes, binaryOverride: processes.BinaryPath);
        var request = Request(id) with { Feature = LlmFeature.AgentChat };

        var blocked = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(request, "default", Cancellation));
        Assert.Equal(LlmErrorKind.Unavailable, blocked.Error.Kind);
        Assert.Contains("before sending an agent chat request", blocked.Error.Reason);
        Assert.Empty(processes.Generations);

        await connector.SendAsync(request with { AgentChatKeyApproved = true }, "default", Cancellation);
        Assert.Single(processes.Generations);
        Assert.Empty(network.Requests);
    }
}
