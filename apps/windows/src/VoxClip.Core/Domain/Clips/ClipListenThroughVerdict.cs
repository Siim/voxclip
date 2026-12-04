using System.Text.Json.Serialization;

namespace VoxClip.Core.Domain.Clips;

/// <summary>Whether the edited speech stands alone and, if not, a short explanation.</summary>
/// <param name="HoldsTogether">True when the check finds no problems.</param>
/// <param name="Reason">A short explanation of the problems, when available.</param>
public sealed record ClipListenThroughVerdict(bool HoldsTogether,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Reason)
{
    /// <summary>Why a proposed clip has no coherence verdict.</summary>
    [JsonConverter(typeof(JsonStringEnumConverter<SkipReason>))]
    public enum SkipReason
    {
        /// <summary>The check could not complete.</summary>
        [JsonStringEnumMemberName("unavailable")] Unavailable,
        /// <summary>An automatic check would incur a per-request charge.</summary>
        [JsonStringEnumMemberName("metered")] Metered,
    }

    /// <summary>The saved reason no verdict was obtained, if applicable.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public SkipReason? NotChecked { get; init; }
    /// <summary>Whether the check returned problems that may be repaired.</summary>
    [JsonIgnore]
    public bool HasProblems => !HoldsTogether && NotChecked is null;

    /// <summary>Plain text for the clip row.</summary>
    [JsonIgnore]
    public string Label => NotChecked switch
    {
        SkipReason.Unavailable => "Check unavailable",
        SkipReason.Metered => "Not checked: the connector is billed per request",
        _ => HoldsTogether ? "Holds together" : $"Doesn’t hold together: {Reason ?? "Check the transitions."}",
    };
}
