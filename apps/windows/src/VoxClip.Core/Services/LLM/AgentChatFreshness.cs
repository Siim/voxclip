using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Shared;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

/// <summary>What a turn paused on a question parked over: a hash of the whole project as the save writes it (#114 round 7).
/// Any change anywhere starts the answer again. Only the paused turn's own record is left out, because its question, answer
/// and state change when the creator answers; its rows, events, offers and Keep mark stay in, so a decision on them counts.
/// The stamps every save writes are left out too. The Mac hashes the same canonical text, so both apps agree on what changed
/// (shared/fixtures/agent-chat/freshness-cases.json).</summary>
internal static class ProjectFreshness
{
    /// <summary>Top-level members every save stamps: when and by which app, never what the project holds.</summary>
    internal static readonly IReadOnlySet<string> SaveStamps = new HashSet<string>(StringComparer.Ordinal) { "modifiedAt", "savedBy" };

    /// <summary>What stays of the paused turn: the decisions the creator can make on it while it waits.</summary>
    internal static readonly IReadOnlySet<string> PausedTurnKeeps = new HashSet<string>(StringComparer.Ordinal) { "id", "changes", "events", "offers", "wasKept" };

    /// <summary>Arrays that hold a set: their order never changes the project.</summary>
    internal static readonly IReadOnlySet<string> Unordered = new HashSet<string>(StringComparer.Ordinal) { "edits/cutWordIds", "edits/cutPauseIds", "edits/keptPauseIds" };

    /// <summary>The hex SHA-256 of the canonical text, or null when the project can't be written (then any answer starts
    /// again).</summary>
    internal static string? Digest(ClipProject project, string? excludingTurn) =>
        CanonicalText(project, excludingTurn) is { } text ? Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text))) : null;

    /// <summary>The saved bytes read back as JSON and written again canonically: members sorted by their UTF-8 bytes, null
    /// and empty members left out, set-like arrays sorted, numbers in one shortest form, and the paused turn cut to its
    /// decisions.</summary>
    internal static string? CanonicalText(ClipProject project, string? excludingTurn)
    {
        JsonNode? root;
        try { root = JsonNode.Parse(ProjectSerialization.SerializeForSave(project)); }
        catch (Exception error) when (error is JsonException or VoxClipException or InvalidOperationException or ArgumentException) { return null; }
        return Canonical(root, "", excludingTurn) ?? "{}";
    }

    /// <summary>Null stands for an absent member: null, an empty array or an empty object.</summary>
    private static string? Canonical(JsonNode? node, string path, string? turnId)
    {
        switch (node)
        {
            case null: return null;
            case JsonArray array:
            {
                var items = array.AsEnumerable();
                if (path == "agentThread/turns" && turnId is not null)
                    items = items.Select(item => item is JsonObject turn && turn["id"] is JsonValue id && id.GetValueKind() == JsonValueKind.String && id.GetValue<string>() == turnId
                        ? new JsonObject(turn.Where(member => PausedTurnKeeps.Contains(member.Key)).Select(member => KeyValuePair.Create(member.Key, member.Value?.DeepClone())))
                        : item);
                var parts = items.Select(item => Canonical(item, path, turnId) ?? "null").ToList();
                if (Unordered.Contains(path)) parts.Sort(Utf8Order);
                return parts.Count == 0 ? null : "[" + string.Join(",", parts) + "]";
            }
            case JsonObject members:
            {
                var parts = new List<(string Key, string Text)>();
                foreach (var (key, member) in members)
                {
                    if (path.Length == 0 && SaveStamps.Contains(key)) continue;
                    if (Canonical(member, path.Length == 0 ? key : path + "/" + key, turnId) is { } text) parts.Add((key, Quoted(key) + ":" + text));
                }
                parts.Sort((left, right) => Utf8Order(left.Key, right.Key));
                return parts.Count == 0 ? null : "{" + string.Join(",", parts.Select(part => part.Text)) + "}";
            }
            default:
                var value = node.AsValue();
                return value.GetValueKind() switch
                {
                    JsonValueKind.True => "true",
                    JsonValueKind.False => "false",
                    JsonValueKind.Number => CanonicalNumber(value.GetValue<double>()),
                    JsonValueKind.String => Quoted(value.GetValue<string>()),
                    _ => null,
                };
        }
    }

    private static int Utf8Order(string left, string right) => Encoding.UTF8.GetBytes(left).AsSpan().SequenceCompareTo(Encoding.UTF8.GetBytes(right));

    private static string Quoted(string text)
    {
        var builder = new StringBuilder("\"");
        foreach (var rune in text.EnumerateRunes())
        {
            if (rune.Value == '"') builder.Append("\\\"");
            else if (rune.Value == '\\') builder.Append("\\\\");
            else if (rune.Value < 0x20) builder.Append('\\').Append('u').Append(rune.Value.ToString("x4", CultureInfo.InvariantCulture));
            else builder.Append(rune.ToString());
        }
        return builder.Append('"').ToString();
    }

    /// <summary>Whole numbers below 10^15 as integers; anything else as its shortest round-trip digits,
    /// <c>d.ddde&lt;exponent&gt;</c>.</summary>
    internal static string CanonicalNumber(double value)
    {
        if (value == 0) return "0";
        if (value == Math.Round(value) && Math.Abs(value) < 1e15) return ((long)value).ToString(CultureInfo.InvariantCulture);
        var text = value.ToString("R", CultureInfo.InvariantCulture);
        var negative = text.StartsWith('-');
        if (negative) text = text[1..];
        var pieces = text.ToLowerInvariant().Split('e', 2);
        var mantissa = pieces[0].Split('.', 2);
        var whole = mantissa[0];
        var fraction = mantissa.Length > 1 ? mantissa[1] : "";
        var exponent = (pieces.Length > 1 ? int.Parse(pieces[1], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture) : 0) + whole.Length - 1;
        var digits = whole + fraction;
        var leading = digits.Length - digits.TrimStart('0').Length;
        digits = digits.TrimStart('0').TrimEnd('0');
        exponent -= leading;
        var tail = digits[1..];
        return (negative ? "-" : "") + digits[0] + (tail.Length == 0 ? "" : "." + tail) + "e" + exponent.ToString(CultureInfo.InvariantCulture);
    }
}
