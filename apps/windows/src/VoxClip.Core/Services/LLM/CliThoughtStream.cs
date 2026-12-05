using System.Text.Json;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Services.LLM;

internal sealed class CliThoughtStream(ConnectorId connector)
{
    private string partial = "";
    private int? thinkingIndex;
    private static readonly Regex KeyPrefix = new(@"\b(?:sk[-_]|xai-|gh[pousr]_|github_pat_|AIza)[A-Za-z0-9_-]*", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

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
                    (kind == "reasoning" || kind == "agent_message" && Text(item, "phase") == "commentary") ? VisibleThought(Text(item, "text")) : null;
            }
            if (Text(entry, "type") != "stream_event" || Text(entry, "parent_tool_use_id") is not null) return null;
            var message = Property(entry, "event");
            var index = Property(message, "index") is { ValueKind: JsonValueKind.Number } number && number.TryGetInt32(out var value) ? value : (int?)null;
            switch (Text(message, "type"))
            {
                case "content_block_start":
                    var block = Property(message, "content_block");
                    thinkingIndex = Text(block, "type") == "thinking" ? index : null;
                    partial = thinkingIndex is null ? "" : Text(block, "thinking") ?? "";
                    return thinkingIndex is null ? null : VisibleThought(partial);
                case "content_block_stop":
                    if (index == thinkingIndex) thinkingIndex = null;
                    return null;
                case "content_block_delta": break;
                default: return null;
            }
            var delta = Property(message, "delta");
            if (index is null || index != thinkingIndex || Text(delta, "type") != "thinking_delta" || Text(delta, "thinking") is not { } text ||
                System.Text.Encoding.UTF8.GetByteCount(partial) + System.Text.Encoding.UTF8.GetByteCount(text) > 4096)
            {
                thinkingIndex = null;
                return null;
            }
            partial += text;
            return VisibleThought(partial);
        }
        catch (JsonException) { return null; }
    }

    private static string? VisibleThought(string? text)
    {
        var visible = text?.Trim();
        if (string.IsNullOrEmpty(visible) || System.Text.Encoding.UTF8.GetByteCount(visible) > 4096 || visible.StartsWith('[') ||
            visible.Contains('{') || visible.Contains('}') || visible.Contains("```", StringComparison.Ordinal)) return null;
        try { using var json = JsonDocument.Parse(visible); return null; }
        catch (JsonException) { }
        var safe = KeyPrefix.Replace(new Redactor().Redact(visible), "[REDACTED]");
        return safe[..Math.Min(safe.Length, 600)];
    }

    private static JsonElement Property(JsonElement entry, string name) => entry.ValueKind == JsonValueKind.Object && entry.TryGetProperty(name, out var value) ? value : default;
    private static string? Text(JsonElement entry, string name) => Property(entry, name) is { ValueKind: JsonValueKind.String } value ? value.GetString() : null;
}
