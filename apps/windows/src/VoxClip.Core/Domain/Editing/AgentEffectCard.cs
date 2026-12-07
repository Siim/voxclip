#pragma warning disable CS1591
using System.Text.Json;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Editing;

public enum AgentEffectCardState { Preview, Kept, Undone }

public sealed record AgentEffectCard(string TurnId, string ChangeId, string Path, ClipEffect? Effect, MotionCue? Motion, AgentEffectCardState State)
{
    public string? ClipId => Effect?.ClipId ?? Motion?.ClipID;
    public double Start => Effect?.Start ?? Motion?.SourceStart ?? 0;
    public double End => Effect?.End ?? Motion?.SourceEnd ?? 0;
    public string Title => Effect?.Kind switch
    {
        "blur" => "Blur", "pixelate" => "Pixelate", "title" or "lowerThird" => "Overlay text",
        "sticker" => "Emoji", "sound" => "Sound effect", _ => "Zoom"
    };

    public static AgentEffectCard[] ForTurn(AgentTurn turn, Project project) => turn.Changes
        .SelectMany(change => change.Patch.Select(patch => FromPatch(turn, change, patch, project)))
        .OfType<AgentEffectCard>().ToArray();

    private static AgentEffectCard? FromPatch(AgentTurn turn, AgentChange change, AgentPatch patch, Project project)
    {
        if (patch.BeforeMissing != true || AgentPatchPath.Tokens(patch.Path) is not
            [{ Member: false } root, { Member: true } member]) return null;
        var wire = root.Name == "clipEffects" ? project.ClipEffects.FirstOrDefault(item => item.GetProperty("id").GetString() == member.Name) : default;
        var motion = root.Name == "motionCues" ? project.MotionCues.FirstOrDefault(item => item.Id == member.Name) : null;
        var state = change.State == AgentChangeState.Undone || (wire.ValueKind == JsonValueKind.Undefined && motion is null) ? AgentEffectCardState.Undone
            : turn.WasKept == true || turn.State == AgentTurnState.Kept || turn.IsIndividuallyKept(patch) ? AgentEffectCardState.Kept
            : AgentEffectCardState.Preview;
        ClipEffect? effect = null;
        try
        {
            if (root.Name == "clipEffects") effect = ClipEffect.Parse(wire.ValueKind == JsonValueKind.Undefined ? patch.After : wire);
            if (root.Name == "motionCues") motion ??= patch.After.Deserialize(ProjectJsonContext.Default.MotionCue);
        }
        catch (JsonException) { return null; }
        if (motion is null && effect?.Kind is not ("blur" or "pixelate" or "title" or "lowerThird" or "sticker" or "sound")) return null;
        return new(turn.Id, change.Id, patch.Path, effect, motion, state);
    }
}
