using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Clips;

/// <summary>Whether the edited speech stands alone and, if not, a short explanation.</summary>
/// <param name="HoldsTogether">True when the check finds no problems.</param>
/// <param name="Reason">A short explanation of the problems, when available.</param>
public sealed record ClipListenThroughVerdict(bool HoldsTogether,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Reason = null)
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

/// <summary>Invalidation of saved listen-through results after a playback edit.</summary>
public static class ListenThroughEdits
{
    /// <summary>Clears results for clips whose enabled voice replacements change the spoken wording.</summary>
    public static Project AfterVoiceEdit(Project previous, Project next)
    {
        if (previous.VoiceLab.Segments.SequenceEqual(next.VoiceLab.Segments) || EditingEngine.FromProject(next) is not { } state) return next;
        var changed = false;
        var clips = next.Edits.Clips.Select(clip =>
        {
            if (clip.ListenThrough is null) return clip;
            var parts = StoryClips.Times(clip, state.Transcript.Words);
            IEnumerable<(double Start, double End, string Text)> Rewrites(Project project) => project.VoiceLab.Segments
                .Where(segment => segment.Enabled && segment.Text is { } text && text.Original != text.New &&
                    parts.Any(part => part.Start < segment.Replace.End && segment.Replace.Start < part.End))
                .Select(segment => (segment.Replace.Start, segment.Replace.End, segment.Text!.New)).OrderBy(rewrite => rewrite.Start);
            if (Rewrites(previous).SequenceEqual(Rewrites(next))) return clip;
            changed = true;
            return clip with { ListenThrough = null };
        }).ToArray();
        return changed ? next with { Edits = next.Edits with { Clips = clips } } : next;
    }
}
