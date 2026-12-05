using System.Text.Json;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Services.LLM;

internal sealed class CliThoughtStream(ConnectorId connector)
{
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
                return Text(entry, "type") == "item.completed" && Text(item, "type") == "reasoning"
                    ? VisibleThought(Text(item, "text")) : null;
            }
            var blocks = Property(Property(entry, "message"), "content");
            if (Text(entry, "type") != "assistant" || Property(entry, "parent_tool_use_id").ValueKind is not (JsonValueKind.Undefined or JsonValueKind.Null) ||
                blocks.ValueKind != JsonValueKind.Array) return null;
            for (var index = blocks.GetArrayLength() - 1; index >= 0; index--)
            {
                var block = blocks[index];
                if (Text(block, "type") == "thinking" && VisibleThought(Text(block, "thinking")) is { } thought) return thought;
            }
            return null;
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
