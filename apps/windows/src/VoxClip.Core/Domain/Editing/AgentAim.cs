#pragma warning disable CS1591
using System.Globalization;
using System.Text.Json.Serialization;

namespace VoxClip.Core.Domain.Editing;

[JsonConverter(typeof(AgentEnumConverter<AgentAimKind>))]
public enum AgentAimKind { Clip, Moment, Range, Words, Change }

public sealed record AgentAim(
    AgentAimKind Kind,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ClipId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Seconds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Start = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? End = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? RecordingKey = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? WordIds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? TurnId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChangeId = null)
{
    public static AgentAim Clip(string? clipId) => new(AgentAimKind.Clip, ClipId: clipId);
    public static AgentAim Moment(string clipId, double seconds) => new(AgentAimKind.Moment, ClipId: clipId, Seconds: seconds);
    public static AgentAim Range(string clipId, double start, double end) => new(AgentAimKind.Range, ClipId: clipId, Start: start, End: end);
    public static AgentAim Words(string recordingKey, IReadOnlyList<string> wordIds) => new(AgentAimKind.Words, RecordingKey: recordingKey, WordIds: wordIds);
    public static AgentAim Change(string turnId, string changeId) => new(AgentAimKind.Change, TurnId: turnId, ChangeId: changeId);

    public static string Time(double seconds)
    {
        var whole = (long)Math.Clamp(double.IsFinite(seconds) ? seconds : 0, 0, int.MaxValue);
        return string.Create(CultureInfo.InvariantCulture, $"{whole / 60}:{whole % 60:00}");
    }

    public static string Span(double start, double end) => $"{Time(start)}–{Time(end)}";
}
