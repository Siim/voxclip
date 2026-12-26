using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

public sealed class HarnessHttpTests
{
    /// <summary>
    /// Claude Code drops a server's whole tool list when one input schema's root is not an object (Claude Code 2.1.341
    /// saw no VoxClip tools at all while propose_timeline's schema root was a bare oneOf).
    /// </summary>
    [Fact]
    public void EveryLiveToolSchemaIsOneRootObject()
    {
        var tools = HarnessToolDefinition.McpDefinitions(FixtureLoader.SharedRoot);
        Assert.Equal(HarnessToolDefinition.AgentTools.Count, tools.Count);
        foreach (var tool in tools.OfType<JsonObject>())
        {
            var schema = Assert.IsType<JsonObject>(tool["inputSchema"]);
            Assert.Equal("object", (string?)schema["type"]);
            foreach (var combinator in new[] { "oneOf", "anyOf", "allOf" }) Assert.False(schema.ContainsKey(combinator), $"{tool["name"]} {combinator}");
        }
        var proposal = tools.OfType<JsonObject>().Single(tool => (string?)tool["name"] == "propose_timeline");
        Assert.NotNull(proposal["inputSchema"]!["properties"]!["timelines"]);
        Assert.NotNull(proposal["inputSchema"]!["properties"]!["parts"]);
    }

    [Fact]
    public async Task AuthenticLiveToolsAndShutdown()
    {
        var ct = TestContext.Current.CancellationToken;
        var tools = HarnessToolDefinition.AgentTools;
        var definitions = HarnessToolDefinition.AgentDefinitions(FixtureLoader.SharedRoot);
        var rpc = new HarnessRpc(tools, definitions, "Read the open project.", (tool, arguments, _) =>
            tool == HarnessTool.ReadClips && (arguments.ValueKind == System.Text.Json.JsonValueKind.Undefined || !arguments.EnumerateObject().Any())
                ? Task.FromResult(new HarnessResult(new JsonObject { ["clips"] = new JsonArray() }))
                : throw new HarnessException("Refused by fixture."));
        using var host = new HarnessHttp(rpc);
        using var client = new HttpClient(new SocketsHttpHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(3) };
        async Task<(HttpStatusCode Status, JsonNode? Body)> Send(string method, object? parameters = null, string? secret = null)
        {
            using var request = new HttpRequestMessage(HttpMethod.Post, host.Url) { Content = JsonContent.Create(new
                { jsonrpc = "2.0", id = 1, method, @params = parameters ?? new { } }) };
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", secret ?? host.Secret);
            request.Headers.Accept.ParseAdd("application/json, text/event-stream");
            request.Content!.Headers.ContentLength = (await request.Content.ReadAsByteArrayAsync(ct)).Length;
            using var reply = await client.SendAsync(request, ct);
            var body = await reply.Content.ReadAsStringAsync(ct);
            return (reply.StatusCode, body.Length == 0 ? null : JsonNode.Parse(body));
        }
        Assert.Equal(HttpStatusCode.Unauthorized, (await Send("initialize", secret: "incorrect")).Status);
        Assert.Equal(HttpStatusCode.OK, (await Send("initialize", new { protocolVersion = "2025-11-25" })).Status);
        var listed = (await Send("tools/list")).Body!["result"]!["tools"]!.AsArray();
        Assert.Equal(tools.Keys.Order(), listed.Select(tool => tool!["name"]!.GetValue<string>()).Order());
        // Codex lists tools with a progress token in `_meta`; a real cursor still has no page to point at.
        var codexList = JsonNode.Parse("""{"_meta":{"progressToken":0},"cursor":null}""");
        Assert.Equal(listed.Count, (await Send("tools/list", codexList)).Body!["result"]!["tools"]!.AsArray().Count);
        Assert.Equal(-32602, (await Send("tools/list", new { cursor = "next" })).Body!["error"]!["code"]!.GetValue<int>());
        Assert.Equal(-32602, (await Send("tools/list", new { _meta = 5 })).Body!["error"]!["code"]!.GetValue<int>());
        Assert.Equal(-32602, (await Send("tools/list", new { _meta = new { progressToken = true } })).Body!["error"]!["code"]!.GetValue<int>());
        var call = (await Send("tools/call", new { name = "read_clips" })).Body!["result"]!;
        Assert.Empty(call["structuredContent"]!["clips"]!.AsArray());
        var refusal = (await Send("tools/call", new { name = "read_clips", arguments = new { project = "other" } })).Body!["result"]!;
        Assert.True(refusal["isError"]!.GetValue<bool>());
        host.Dispose();
        await Assert.ThrowsAsync<HttpRequestException>(() => Send("tools/list"));
    }

    /// <summary>
    /// Codex gives the model only an answer's structuredContent when it has one and drops every content block with it,
    /// pictures included (codex-rs CallToolResult::as_function_call_output_payload, PreferStructured by default). An answer
    /// with pictures carries its fields only in its JSON text, before the pictures; one without keeps both copies.
    /// </summary>
    [Fact]
    public async Task AnAnswerWithPicturesKeepsItsFieldsInItsTextOnly()
    {
        var ct = TestContext.Current.CancellationToken;
        var rpc = new HarnessRpc(HarnessToolDefinition.AgentTools, HarnessToolDefinition.AgentDefinitions(FixtureLoader.SharedRoot),
            "Read the open project.", (tool, _, _) => Task.FromResult(tool == HarnessTool.ReadFrames
                ? new HarnessResult(new JsonObject { ["frames"] = new JsonArray(new JsonObject { ["actual"] = 1.5 }) }, [new HarnessFrame(1.5, 1.5, "AAEC")])
                : new HarnessResult(new JsonObject { ["clips"] = new JsonArray() })));
        async Task<JsonObject> Call(string body) => (await rpc.ReceiveAsync(System.Text.Encoding.UTF8.GetBytes(body), ct))!;
        await Call("""{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}""");
        await Call("""{"jsonrpc":"2.0","id":3,"method":"tools/list"}""");
        var look = (await Call("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"read_frames"}}"""))["result"]!.AsObject();
        Assert.False(look.ContainsKey("structuredContent"), look.ToJsonString());
        var content = look["content"]!.AsArray();
        Assert.Equal(2, content.Count);
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse((string)content[0]!["text"]!), JsonNode.Parse("""{"frames":[{"actual":1.5}]}""")));
        Assert.True(JsonNode.DeepEquals(content[1], JsonNode.Parse("""{"type":"image","mimeType":"image/jpeg","data":"AAEC"}""")));
        var clips = (await Call("""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"read_clips"}}"""))["result"]!.AsObject();
        Assert.True(JsonNode.DeepEquals(clips["structuredContent"], JsonNode.Parse("""{"clips":[]}""")));
        Assert.Equal("""{"clips":[]}""", (string?)clips["content"]![0]!["text"]);
    }
}
