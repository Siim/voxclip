using System.Text.Json.Serialization;
using System.Globalization;

namespace VoxClip.Core.Domain.Shared;

/// <summary>A creator annotation anchored to the raw recording.</summary>
/// <param name="Id">Stable note identifier.</param>
/// <param name="RecordingKey">Source recording identity.</param>
/// <param name="Seconds">Source-local start time.</param>
/// <param name="Text">Creator's words.</param>
/// <param name="Spoken">Whether the note was transcribed from speech.</param>
/// <param name="CreatedAt">Original creation time.</param>
public sealed record RecordingNote(string Id, string RecordingKey, double Seconds, string Text, bool Spoken, DateTimeOffset CreatedAt)
{
    /// <summary>Optional source-local end time.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? EndSeconds { get; init; }
}

/// <summary>Renders source-local creator notes without including file paths.</summary>
public static class RecordingNotes
{
    /// <summary>Finds the recording's file name by content or recording identity.</summary>
    public static string RecordingName(ProjectMedia media, string key)
    {
        var source = new[] { media.Source }.Concat(media.AdditionalSources ?? [])
            .FirstOrDefault(candidate => candidate.ContentKey == key || candidate.FootageKey == key);
        if (source is null) return "Recording unavailable";
        var name = source.AbsolutePath.Replace('\\', '/').Split('/')[^1];
        return name.Length == 0 ? "Recording unavailable" : name;
    }

    /// <summary>Formats source seconds for a note's time label.</summary>
    public static string Time(double seconds)
    {
        var whole = double.IsFinite(seconds) ? (int)Math.Clamp(seconds, 0, int.MaxValue) : 0;
        return string.Create(CultureInfo.InvariantCulture, $"{whole / 60}:{whole % 60:00}");
    }

    /// <summary>The request section, or an empty string when the creator has no notes.</summary>
    public static string RequestBlock(Project project) => project.Notes is { Count: > 0 } notes
        ? "\n\nThe creator's notes on the recordings:\n" + string.Join("\n", notes.Select(note =>
            $"- {RecordingName(project.Media, note.RecordingKey)} · {Time(note.Seconds)}{(note.EndSeconds is { } end ? "–" + Time(end) : "")}: {note.Text}"))
        : "";
}
