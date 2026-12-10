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
        var call = (await Send("tools/call", new { name = "read_clips" })).Body!["result"]!;
        Assert.Empty(call["structuredContent"]!["clips"]!.AsArray());
        var refusal = (await Send("tools/call", new { name = "read_clips", arguments = new { project = "other" } })).Body!["result"]!;
        Assert.True(refusal["isError"]!.GetValue<bool>());
        host.Dispose();
        await Assert.ThrowsAsync<HttpRequestException>(() => Send("tools/list"));
    }
}
