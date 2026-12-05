using System.Text.Json;

namespace VoxClip.Core.Services.LLM;

internal sealed class CliThoughtStream(ConnectorId connector)
{
    private string partial = "";
    private bool structured;

    internal string? Consume(ReadOnlyMemory<byte> line)
    {
        try
        {
            using var json = JsonDocument.Parse(line);
            var entry = json.RootElement;
            if (connector == ConnectorId.Codex)
            {
                var item = Property(entry, "item");
                var kind = Text(item, "type");
                return Text(entry, "type") is "item.updated" or "item.completed" &&
                    (kind == "reasoning" || kind == "agent_message" && Text(item, "phase") == "commentary") ? Text(item, "text") : null;
            }
            if (Text(entry, "type") != "stream_event" || Text(entry, "parent_tool_use_id") is not null) return null;
            var message = Property(entry, "event");
            if (Text(message, "type") == "content_block_start") { partial = ""; structured = false; }
            var delta = Property(message, "delta");
            if (Text(delta, "type") != "text_delta" || Text(delta, "text") is not { } text || structured || partial.Length >= 600) return null;
            partial += text[..Math.Min(text.Length, 600 - partial.Length)];
            var visible = partial.Trim();
            structured = visible.StartsWith('{') || visible.StartsWith('[') || visible.StartsWith("```", StringComparison.Ordinal);
            return structured || visible.Length == 0 ? null : visible;
        }
        catch (JsonException) { return null; }
    }

    private static JsonElement Property(JsonElement entry, string name) => entry.ValueKind == JsonValueKind.Object && entry.TryGetProperty(name, out var value) ? value : default;
    private static string? Text(JsonElement entry, string name) => Property(entry, name) is { ValueKind: JsonValueKind.String } value ? value.GetString() : null;
}
