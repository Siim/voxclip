using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Autopilot;

#pragma warning disable CS1591
public sealed record ClipProposal(ClipProposal.TargetChoice Target, string Reason)
{
    public sealed record Part(int StartWord, int EndWord,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? TakeReason = null,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] JoinTransition? Transition = null,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? TransitionSeconds = null,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? AudioOffsetSeconds = null);
    public sealed record NewClip(string Kind, string Title);
    public sealed record TargetChoice(string? ClipId = null, NewClip? New = null);
    public sealed record MusicChoice(string? TrackId = null, string? Brief = null)
    {
        /// <summary>Optional timeline placement and audio shaping.</summary>
        public ClipPlanMusicShape? Shape { get; init; }
    }

    public IReadOnlyList<Part>? Parts { get; init; }
    public IReadOnlyList<ClipAutopilotPlan.Cut>? Cuts { get; init; }
    public IReadOnlyList<ClipAutopilotPlan.PauseCut>? PauseCuts { get; init; }
    public IReadOnlyList<ClipAutopilotPlan.Correction>? Corrections { get; init; }
    public string? CaptionStyle { get; init; }
    public ClipAutopilotFont? Font { get; init; }
    [JsonPropertyName("case")] public ClipAutopilotCaptionCase? TextCase { get; init; }
    public int? WordsPerCaption { get; init; }
    public ClipAutopilotPlan.Look? Look { get; init; }
    public ClipAutopilotPlan.Speed? Speed { get; init; }
    public string? Hook { get; init; }
    public string? Title { get; init; }
    public string? PostText { get; init; }
    public string? CoverTitle { get; init; }
    public MusicChoice? Music { get; init; }
    public IReadOnlyList<ClipPlanEffect>? Effects { get; init; }
    public IReadOnlyList<ClipAutopilotPlan.Rewrite>? Rewrites { get; init; }

    public static ClipProposal FromPlan(ClipAutopilotPlan plan, string clipId, Project project)
    {
        var existing = project.Edits.Clips.FirstOrDefault(clip => clip.Id == clipId);
        var proposal = plan.CanonicalProposal(existing?.Id);
        return existing?.Parts is not null && plan.OrderedParts is null ? proposal with { Parts = null } : proposal;
    }
}
#pragma warning restore CS1591
