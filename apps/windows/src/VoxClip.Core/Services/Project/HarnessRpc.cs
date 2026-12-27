using System.Text.Json;
using System.Text.Json.Nodes;

namespace VoxClip.Core.Services.Project;

internal sealed class HarnessRpc(IReadOnlyDictionary<string, HarnessTool> tools, JsonArray definitions, string instructions,
    Func<HarnessTool, JsonElement, CancellationToken, Task<HarnessResult>> dispatch)
{
    private static readonly string[] Versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
    private readonly SemaphoreSlim dispatchGate = new(1);
    private volatile bool initialized;
    private volatile bool hasListedTools;
    internal bool HasListedTools => hasListedTools;

    internal async Task<JsonObject?> ReceiveAsync(ReadOnlyMemory<byte> bytes, CancellationToken ct)
    {
        try
        {
            using var document = JsonDocument.Parse(bytes);
            var request = document.RootElement;
            if (request.ValueKind != JsonValueKind.Object || String(request, "jsonrpc") != "2.0" || String(request, "method") is not { } method)
                return Error(null, -32600, "Invalid request.");
            if (!request.TryGetProperty("id", out var id)) return null;
            if (id.ValueKind != JsonValueKind.String && !(id.ValueKind == JsonValueKind.Number && double.IsInteger(id.GetDouble())))
                return Error(null, -32600, "Invalid request id.");
            id = id.Clone();
            var hasParams = request.TryGetProperty("params", out var fields);
            if (hasParams && fields.ValueKind != JsonValueKind.Object) return Error(id, -32602, "Expected an object for params.");
            if (method == "initialize")
            {
                if (String(fields, "protocolVersion") is not { } asked) return Error(id, -32602, "Missing protocol version.");
                initialized = true;
                return Reply(id, new JsonObject
                {
                    ["protocolVersion"] = Versions.Contains(asked) ? asked : Versions[0],
                    ["capabilities"] = new JsonObject { ["tools"] = new JsonObject() },
                    ["serverInfo"] = new JsonObject { ["name"] = "voxclip", ["version"] = AppVersion.Current },
                    ["instructions"] = instructions
                });
            }
            if (method == "ping") return Reply(id, new JsonObject());
            if (!initialized) return Error(id, -32002, "Initialize first.");
            if (method == "tools/list")
            {
                // MCP allows `_meta` on any request (Codex sends a progress token); there is only one page, so no cursor.
                if (hasParams && fields.EnumerateObject().Any(field =>
                        !(field.Name == "_meta" && field.Value.ValueKind == JsonValueKind.Object &&
                          (!field.Value.TryGetProperty("progressToken", out var token) ||
                           token.ValueKind is JsonValueKind.String or JsonValueKind.Number)) &&
                        !(field.Name == "cursor" && field.Value.ValueKind == JsonValueKind.Null)))
                    return Error(id, -32602, "There is no tools cursor.");
                hasListedTools = true;
                return Reply(id, new JsonObject { ["tools"] = definitions.DeepClone() });
            }
            if (method != "tools/call") return Error(id, -32601, "Method not found.");
            if (!HasListedTools) return Error(id, -32002, "List tools first.");
            if (String(fields, "name") is not { } name || !tools.TryGetValue(name, out var tool) ||
                fields.EnumerateObject().Any(field => field.Name is not ("name" or "arguments" or "_meta")))
                return Error(id, -32602, "Unknown tool or invalid call.");
            fields.TryGetProperty("arguments", out var arguments);
            try
            {
                await dispatchGate.WaitAsync(ct).ConfigureAwait(false);
                HarnessResult result;
                try { result = await dispatch(tool, arguments, ct).ConfigureAwait(false); }
                finally { dispatchGate.Release(); }
                var content = new JsonArray(Text(result.Fields.ToJsonString()));
                if (result.Frames is not null)
                    foreach (var frame in result.Frames)
                        content.Add((JsonNode)new JsonObject { ["type"] = "image", ["mimeType"] = "image/jpeg", ["data"] = frame.Jpeg });
                // An answer with pictures carries its fields only in its JSON text, before the pictures: Claude Code and
                // Codex give the model only structuredContent when an answer has it, and Codex drops the pictures with the
                // text (doc/harness.md).
                var reply = new JsonObject { ["content"] = content };
                if (result.Frames is not { Count: > 0 }) reply["structuredContent"] = result.Fields;
                return Reply(id, reply);
            }
            catch (HarnessException error) { return Refusal(id, error.Message); }
            catch (Exception) when (!ct.IsCancellationRequested)
            {
                return Refusal(id, "VoxClip couldn't complete this request. No project edits were applied.");
            }
        }
        catch (JsonException) { return Error(null, -32700, "Invalid JSON."); }
    }

    private static string? String(JsonElement owner, string name) => owner.ValueKind == JsonValueKind.Object &&
        owner.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    private static JsonObject Text(string text) => new() { ["type"] = "text", ["text"] = text };
    private static JsonObject Refusal(JsonElement id, string message) =>
        Reply(id, new JsonObject { ["isError"] = true, ["content"] = new JsonArray(Text(message)) });
    private static JsonObject Reply(JsonElement id, JsonObject result) => new()
        { ["jsonrpc"] = "2.0", ["id"] = JsonNode.Parse(id.GetRawText()), ["result"] = result };
    internal static JsonObject Error(JsonElement? id, int code, string message) => new()
        { ["jsonrpc"] = "2.0", ["id"] = id is { } value ? JsonNode.Parse(value.GetRawText()) : null,
          ["error"] = new JsonObject { ["code"] = code, ["message"] = message } };
}
