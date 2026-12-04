using System.Text.Json.Serialization;

namespace VoxClip.Core.Domain.Clips;

/// <summary>Whether the edited speech stands alone and, if not, a short explanation.</summary>
/// <param name="HoldsTogether">True when the check finds no problems.</param>
/// <param name="Reason">A short explanation of the problems, when available.</param>
public sealed record ClipListenThroughVerdict(bool HoldsTogether,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Reason)
{
    /// <summary>Plain text for the clip row.</summary>
    [JsonIgnore]
    public string Label => HoldsTogether ? "Holds together" : $"Doesn’t hold together: {Reason ?? "Check the transitions."}";
}
