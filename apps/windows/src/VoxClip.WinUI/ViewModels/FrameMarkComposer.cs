using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Services.LLM;

namespace VoxClip.App.ViewModels;

internal sealed class FrameMarkComposer
{
    internal sealed record Entry(AgentAim Aim, AgentAim? Previous, LlmImage Attachment);
    private readonly List<Entry> entries = [];

    internal static bool ShowsTool(bool? playing, bool hasPicture) => playing == false && hasPicture;
    internal static FrameMark KeyboardBox => FrameMark.Box(new(0.375, 0.375, 0.25, 0.25));

    internal void Remember(Entry entry)
    {
        entries.Add(entry);
        if (entries.Count > 16) entries.RemoveAt(0);
    }

    internal Entry? Undo(AgentAim? current)
    {
        if (entries.LastOrDefault() is not { } last || !last.Aim.IsSameMark(current)) return null;
        entries.RemoveAt(entries.Count - 1);
        return last;
    }

    /// <summary>The mark on the viewer: its stored source-space shape drawn through the viewer's current mapping (crop, flip,
    /// rotation and reframing), so it stays on the marked content when that mapping changes.</summary>
    internal static FrameMark? Shown(AgentAim? aim, string? clip, double time, (ProjectClipControls? Controls, ClipEffectRect Crop)? framing) =>
        aim is { Kind: AgentAimKind.Mark, Seconds: { } seconds, Shape: { } shape } && aim.ClipId == clip && Math.Abs(time - seconds) < 0.02 &&
        framing is { } mapping ? shape.Map(mapping.Controls, mapping.Crop) : null;

    internal LlmImage? Image(AgentAim aim) => entries.LastOrDefault(entry => entry.Aim.IsSameMark(aim))?.Attachment;

    internal static FrameMark Nudge(FrameMark box, double dx, double dy, bool resize)
    {
        if (box.Region() is not { } rect) return KeyboardBox;
        var width = Math.Clamp(rect.Width + (resize ? dx : 0), FrameMark.MinimumBoxEdge, 1);
        var height = Math.Clamp(rect.Height + (resize ? dy : 0), FrameMark.MinimumBoxEdge, 1);
        return FrameMark.Box(new ClipEffectRect(Math.Clamp(rect.X + (resize ? 0 : dx), 0, 1 - width),
            Math.Clamp(rect.Y + (resize ? 0 : dy), 0, 1 - height), width, height));
    }
}
