using System.Globalization;
using System.Text.Json;

namespace VoxClip.Core.Domain.Shared;

/// <summary>Persisted local open timestamps for recent projects (<c>ui.recentOpenedAt</c>) and shared Home copy formatting
/// (design.md §7, issue #151). Stored locally in <c>settings.json</c>, never in the project file.</summary>
public sealed class RecentOpenHistory
{
    /// <summary>Local UI settings key storing path-to-ISO-8601-UTC open timestamps.</summary>
    public const string SettingsKey = "ui.recentOpenedAt";

    /// <summary>Maximum number of recorded paths retained on save.</summary>
    public const int MaxEntries = 50;

    private readonly Dictionary<string, DateTimeOffset> entries = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>All recorded open timestamps keyed by normalized project path.</summary>
    public IReadOnlyDictionary<string, DateTimeOffset> Entries => entries;

    /// <summary>Decode stored open timestamps from a JSON object element.</summary>
    public static RecentOpenHistory Parse(JsonElement? value)
    {
        var history = new RecentOpenHistory();
        if (value is not { ValueKind: JsonValueKind.Object } obj) return history;
        foreach (var property in obj.EnumerateObject())
        {
            if (property.Value.ValueKind != JsonValueKind.String) continue;
            var text = property.Value.GetString();
            if (string.IsNullOrWhiteSpace(text) || !DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var date)) continue;
            var key = Normalize(property.Name);
            if (key.Length == 0) continue;
            if (history.entries.TryGetValue(key, out var existing) && existing >= date) continue;
            history.entries[key] = date.ToUniversalTime();
        }
        history.TrimToMax();
        return history;
    }

    /// <summary>Encode the recorded open timestamps (capped to <see cref="MaxEntries"/> newest) as a JSON object.</summary>
    public JsonElement Serialize()
    {
        TrimToMax();
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream))
        {
            writer.WriteStartObject();
            foreach (var pair in entries.OrderByDescending(item => item.Value).ThenBy(item => item.Key, StringComparer.OrdinalIgnoreCase))
                writer.WriteString(pair.Key, pair.Value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", CultureInfo.InvariantCulture));
            writer.WriteEndObject();
        }
        using var doc = JsonDocument.Parse(stream.ToArray());
        return doc.RootElement.Clone();
    }

    /// <summary>Return the last recorded open timestamp for <paramref name="path"/>, or null if none is stored.</summary>
    public DateTimeOffset? OpenedAt(string path)
    {
        var key = Normalize(path);
        return key.Length > 0 && entries.TryGetValue(key, out var date) ? date : null;
    }

    /// <summary>Record a successful open timestamp for <paramref name="path"/>.</summary>
    public void Record(string path, DateTimeOffset? at = null)
    {
        var key = Normalize(path);
        if (key.Length == 0) return;
        entries[key] = (at ?? DateTimeOffset.UtcNow).ToUniversalTime();
        TrimToMax();
    }

    /// <summary>Move an entry when a project is saved to a new path.</summary>
    public void Move(string oldPath, string newPath, DateTimeOffset? at = null)
    {
        var oldKey = Normalize(oldPath);
        var newKey = Normalize(newPath);
        DateTimeOffset? previous = oldKey.Length > 0 && entries.Remove(oldKey, out var existing) ? existing : null;
        if (newKey.Length == 0) return;
        if ((at ?? previous) is { } effective)
        {
            entries[newKey] = effective.ToUniversalTime();
            TrimToMax();
        }
    }

    /// <summary>Remove any stored open timestamp for <paramref name="path"/>.</summary>
    public void Remove(string path)
    {
        var key = Normalize(path);
        if (key.Length > 0) entries.Remove(key);
    }

    /// <summary>Keeps dates with their files across one Recent edit: a located file takes its date along (the later one when both
    /// have a date), and a removed file's date goes.</summary>
    public void Follow(IReadOnlyList<string> before, IReadOnlyList<string> after)
    {
        for (var index = 0; index < before.Count; index++)
        {
            if (after.Contains(before[index], StringComparer.OrdinalIgnoreCase)) continue;
            if (before.Count != after.Count) Remove(before[index]);
            else Move(before[index], after[index], new[] { OpenedAt(before[index]), OpenedAt(after[index]) }.Max());
        }
    }

    /// <summary>Puts back the dates <paramref name="earlier"/> had for these files, for Undo.</summary>
    public void Restore(RecentOpenHistory earlier, IEnumerable<string> paths)
    {
        foreach (var path in paths)
            if (earlier.OpenedAt(path) is { } date) Record(path, date);
            else Remove(path);
    }

    /// <summary>The Continue editing timestamp line: "Open now" when open, "Last opened &lt;day&gt;" when a local
    /// <c>lastOpenedAt</c> exists, or "Edited &lt;day&gt;" as an honest fallback when it hasn't been recorded yet.</summary>
    public static string ContinueOpenedLine(
        DateTimeOffset? lastOpenedAt,
        DateTimeOffset modifiedAt,
        bool isOpen,
        DateTimeOffset now,
        Func<DateTimeOffset, DateTimeOffset, string> relativeDay)
    {
        if (isOpen) return "Open now";
        var prefix = lastOpenedAt.HasValue ? "Last opened" : "Edited";
        var date = lastOpenedAt ?? modifiedAt;
        var day = relativeDay(date, now);
        var formatted = day is "Today" or "Yesterday" ? day.ToLowerInvariant() : day;
        return $"{prefix} {formatted}";
    }

    /// <summary>Full Take overlay tag on Continue editing: "FULL TAKE / 02:36" (or "FULL TAKE" while loading).</summary>
    public static string FullTakeTag(double? durationSeconds)
    {
        if (durationSeconds is not { } value || ClampedSeconds(value) is not { } total) return "FULL TAKE";
        var hours = total / 3600;
        var minutes = (total % 3600) / 60;
        var seconds = total % 60;
        var clock = hours > 0
            ? string.Format(CultureInfo.InvariantCulture, "{0}:{1:00}:{2:00}", hours, minutes, seconds)
            : string.Format(CultureInfo.InvariantCulture, "{0:00}:{1:00}", minutes, seconds);
        return $"FULL TAKE / {clock}";
    }

    /// <summary>Continue editing summary line: "3 clips · 2:36 edited" when edited duration is known,
    /// falling back to source duration without claiming "edited" when untranscribed.</summary>
    public static string ContinueSummary(int keptClips, double? editedDuration, double? sourceDuration)
    {
        var clips = ClipPhrase(keptClips);
        if (editedDuration is { } edited && double.IsFinite(edited) && edited >= 0)
            return $"{clips} · {ShortDuration(edited)} edited";
        if (sourceDuration is { } source && double.IsFinite(source) && source >= 0)
            return $"{clips} · {ShortDuration(source)}";
        return clips;
    }

    /// <summary>Recent project card metadata line: "5 clips · Today" or "3 clips · Open now".</summary>
    public static string CardMeta(int keptClips, string day, bool isOpen) =>
        $"{ClipPhrase(keptClips)} · {(isOpen ? "Open now" : day)}";

    /// <summary>Format clip count copy ("No clips yet", "1 clip", "N clips").</summary>
    public static string ClipPhrase(int count) => count switch
    {
        <= 0 => "No clips yet",
        1 => "1 clip",
        _ => $"{count} clips"
    };

    /// <summary>Format a non-negative duration as m:ss or h:mm:ss.</summary>
    public static string ShortDuration(double seconds)
    {
        var total = ClampedSeconds(seconds) ?? 0;
        var hours = total / 3600;
        var minutes = (total % 3600) / 60;
        var secs = total % 60;
        return hours > 0
            ? string.Format(CultureInfo.InvariantCulture, "{0}:{1:00}:{2:00}", hours, minutes, secs)
            : string.Format(CultureInfo.InvariantCulture, "{0}:{1:00}", minutes, secs);
    }

    private const double MaxFormattedSeconds = int.MaxValue;

    private static int? ClampedSeconds(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0) return null;
        if (seconds >= MaxFormattedSeconds) return int.MaxValue;
        return (int)Math.Floor(seconds);
    }

    private static string Normalize(string path) => path.Trim();

    private void TrimToMax()
    {
        if (entries.Count <= MaxEntries) return;
        foreach (var drop in entries.OrderByDescending(item => item.Value).ThenBy(item => item.Key, StringComparer.OrdinalIgnoreCase).Skip(MaxEntries).Select(item => item.Key).ToArray())
            entries.Remove(drop);
    }
}
