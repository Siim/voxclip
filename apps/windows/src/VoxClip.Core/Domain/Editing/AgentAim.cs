#pragma warning disable CS1591
using System.Globalization;
using System.Text.Json.Serialization;

namespace VoxClip.Core.Domain.Editing;

[JsonConverter(typeof(AgentEnumConverter<AgentAimKind>))]
public enum AgentAimKind { Clip, Moment, Range, Words, Change, Mark }

/// <summary>Where a mark's source frame sits on its clip now (ADR-R48): <see cref="Edited"/> on the clip clock through the edit
/// plan, which the time label says, and <see cref="Rendered"/> after the clip's speed and speed ramps, where the rendered clip
/// shows that frame.</summary>
public readonly record struct MarkFrameTime(double Edited, double Rendered);

public sealed record AgentAim(
    AgentAimKind Kind,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ClipId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Seconds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Start = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? End = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? RecordingKey = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? WordIds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? TurnId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChangeId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] FrameMark? Shape = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? SourceSeconds = null)
{
    public static AgentAim Clip(string? clipId) => new(AgentAimKind.Clip, ClipId: clipId);
    public static AgentAim Moment(string clipId, double seconds) => new(AgentAimKind.Moment, ClipId: clipId, Seconds: seconds);
    public static AgentAim Range(string clipId, double start, double end) => new(AgentAimKind.Range, ClipId: clipId, Start: start, End: end);
    public static AgentAim Words(string recordingKey, IReadOnlyList<string> wordIds) => new(AgentAimKind.Words, RecordingKey: recordingKey, WordIds: wordIds);
    public static AgentAim Change(string turnId, string changeId) => new(AgentAimKind.Change, TurnId: turnId, ChangeId: changeId);
    public static AgentAim Mark(string? clipId, double seconds, FrameMark shape) => new(AgentAimKind.Mark, ClipId: clipId, Seconds: seconds, Shape: shape);

    /// <summary>A mark drawn at <paramref name="seconds"/> on the clip clock, recorded as one source frame: the recording,
    /// its local time and the source-space shape (ADR-R48). Null when that moment has no source frame.</summary>
    public static AgentAim? Mark(string? clipId, double seconds, FrameMark shape, VoxClip.Core.Domain.Shared.Project project)
    {
        if (!double.IsFinite(seconds) || Timeline(project, clipId) is not { } timeline ||
            ProjectClock.Build(project).LocalTime(timeline.SourceTime(seconds)) is not { } local) return null;
        return (Mark(clipId, seconds, shape) with { RecordingKey = local.Key, SourceSeconds = local.LocalSeconds }).ResolvingMark(project);
    }

    /// <summary>The mark with <see cref="Seconds"/> moved to where its source frame now sits on the aimed clip's clock, or
    /// null when a trim or delete cut that frame from the clip (or the mark has no source frame).</summary>
    public AgentAim? ResolvingMark(VoxClip.Core.Domain.Shared.Project project)
    {
        if (Kind != AgentAimKind.Mark || RecordingKey is not { } key || SourceSeconds is not { } source || Shape?.Region() is null ||
            Timeline(project, ClipId) is not { } timeline || ProjectClock.Build(project).ClockTime(key, source) is not { } clock) return null;
        var edited = timeline.MapTime(clock);
        // A cut frame maps to the nearest kept time, which maps back to a different source frame.
        return Math.Abs(timeline.SourceTime(edited) - clock) < MarkFrameTolerance ? this with { Seconds = edited } : null;
    }

    /// <summary>The mark's source frame mapped through its clip's edit plan and speed (ADR-R48); null when a trim or delete cut the
    /// frame, or the mark has none. Both the recaptured picture and its time label come from this.</summary>
    public MarkFrameTime? FrameTime(VoxClip.Core.Domain.Shared.Project project)
    {
        if (ResolvingMark(project)?.Seconds is not { } edited || Timeline(project, ClipId) is not { } timeline) return null;
        var speed = VoxClip.Core.Domain.Clips.ClipControlsProject.Controls(ClipId, project)?.Speed ?? 1;
        var timing = VoxClip.Core.Domain.Clips.ClipSpeedTiming.ForEffects(speed, timeline.MapTime,
            VoxClip.Core.Domain.Effects.ClipEffects.Rendered(project, ClipId), timeline.MapEndTime);
        return new(edited, timing.Rendered(edited));
    }

    /// <summary>The same marked frame and shape, wherever it now sits on the clip clock.</summary>
    public bool IsSameMark(AgentAim? other) => other is not null && Kind == AgentAimKind.Mark && other.Kind == AgentAimKind.Mark &&
        ClipId == other.ClipId && RecordingKey == other.RecordingKey && SourceSeconds == other.SourceSeconds && Equals(Shape, other.Shape);

    internal const double MarkFrameTolerance = 0.002;

    /// <summary>The aimed clip's timeline, or the project's with no clip; null when the clip is gone.</summary>
    internal static VoxClip.Core.Domain.VoiceLab.RenderTimeline? Timeline(VoxClip.Core.Domain.Shared.Project project, string? clipId)
    {
        if (clipId is not null && !project.Edits.Clips.Any(clip => clip.Id == clipId)) return null;
        try { return VoxClip.Core.Domain.Shared.RenderCallerInputs.Timeline(project, clipId); }
        catch (VoxClip.Core.Domain.Shared.VoxClipException) { return null; }
    }

    public static string Time(double seconds)
    {
        var whole = (long)Math.Clamp(double.IsFinite(seconds) ? seconds : 0, 0, int.MaxValue);
        return string.Create(CultureInfo.InvariantCulture, $"{whole / 60}:{whole % 60:00}");
    }

    public static string Span(double start, double end) => $"{Time(start)}–{Time(end)}";

    public AgentAim? Normalized(double duration, double frameRate, double sampleRate = 48_000)
    {
        switch (Kind)
        {
            case AgentAimKind.Clip: return this;
            case AgentAimKind.Moment:
                return Seconds is { } moment && double.IsFinite(moment) && double.IsFinite(duration) && duration >= 0
                    ? this with { Seconds = Math.Clamp(moment, 0, duration) } : null;
            case AgentAimKind.Mark:
                return Shape?.Region() is not null && Seconds is { } frame && double.IsFinite(frame) && double.IsFinite(duration) && duration > 0
                    ? this with { Seconds = Math.Clamp(frame, 0, duration) } : null;
            case AgentAimKind.Range:
                if (Start is not { } start || End is not { } end || !double.IsFinite(start) || !double.IsFinite(end) ||
                    !double.IsFinite(duration) || duration < 0 || !double.IsFinite(frameRate) || frameRate <= 0 ||
                    !double.IsFinite(sampleRate) || sampleRate <= 0) return null;
                var lower = Math.Clamp(start, 0, duration);
                var upper = Math.Clamp(end, 0, duration);
                return upper > lower && upper - lower + 1 / sampleRate >= 1 / frameRate ? this with { Start = lower, End = upper } : null;
            case AgentAimKind.Words:
                return !string.IsNullOrEmpty(RecordingKey) && WordIds is { Count: > 0 } ids &&
                    ids.All(id => !string.IsNullOrEmpty(id)) && ids.Distinct(StringComparer.Ordinal).Count() == ids.Count ? this : null;
            case AgentAimKind.Change:
                return !string.IsNullOrEmpty(TurnId) && !string.IsNullOrEmpty(ChangeId) ? this : null;
            default: return null;
        }
    }

    public string? Label(string? clip = null, string words = "", string? change = null) => Kind switch
    {
        AgentAimKind.Moment => $"{Time(Seconds ?? 0)} · paused",
        AgentAimKind.Mark => $"Mark at {Time(Seconds ?? 0)} · {clip ?? "Project"}",
        AgentAimKind.Range => $"{Span(Start ?? 0, End ?? 0)} · {clip ?? "Project"}",
        AgentAimKind.Words => WordLabel(words, WordIds?.Count ?? 0),
        AgentAimKind.Change => change ?? "Change",
        _ => null,
    };

    private static string WordLabel(string words, int count)
    {
        var starts = StringInfo.ParseCombiningCharacters(words);
        if (starts.Length > 22)
        {
            var prefix = words[..starts[21]];
            var cut = prefix.LastIndexOf(' ');
            words = (cut > 0 ? prefix[..cut] : prefix) + "…";
        }
        return $"“{words}” · {count} {(count == 1 ? "word" : "words")}";
    }
}
