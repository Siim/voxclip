using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.Controls;

internal sealed class TimelineReviewGesture
{
    internal List<(AgentProposalChange Entry, RectD Bounds)> Targets { get; } = [];
    private (AgentProposalChange Entry, double X, double Y)? press;

    internal void Begin(double x, double y, TimelineItemGesture? gesture = null)
    {
        press = gesture is null or TimelineItemGesture.Move && Hit(x, y) is { } entry ? (entry, x, y) : null;
    }

    internal void Move(double x, double y)
    {
        if (press is { } start && Math.Max(Math.Abs(x - start.X), Math.Abs(y - start.Y)) >= 3) Cancel();
    }

    internal AgentProposalChange? Release(double x, double y)
    {
        Move(x, y);
        var start = press;
        Cancel();
        return start is { } pending && Hit(x, y) is { } hit &&
            hit.Turn.Id == pending.Entry.Turn.Id && hit.Change.Id == pending.Entry.Change.Id ? hit : null;
    }

    internal void Cancel() => press = null;

    private AgentProposalChange? Hit(double x, double y) => Targets.LastOrDefault(target =>
        x >= target.Bounds.X && x <= target.Bounds.X + target.Bounds.Width &&
        y >= target.Bounds.Y && y <= target.Bounds.Y + target.Bounds.Height).Entry;
}
