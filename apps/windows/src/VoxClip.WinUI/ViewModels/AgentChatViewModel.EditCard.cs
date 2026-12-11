using VoxClip.App.Controls;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.ViewModels;

internal sealed partial class AgentChatViewModel
{
    internal enum ChangeCardSource { NeedsYou, Changes, Turn, Timeline }
    private ((string Turn, string Change) Cursor, ChangeCardSource Source)? changeCard;
    private (string Turn, string Change)? changePreview;
    internal ReviewRow? OpenChange => ReviewRows.FirstOrDefault(row => changeCard?.Cursor == Key(row.Entry));
    internal AgentTurns.UndoPlan? ChangeUndoConfirmation { get; private set; }
    internal bool ChangeShowingBefore => changePreview is not null && ComparingBefore;
    internal event Action? ChangeComposerRequested;
    internal event Action? ChangePreviewEnded;
    internal event Action<AgentProposalChange>? ChangePreviewRequested;

    /// <summary>The changes a running Revise targets. With parallel turns that is any running turn, not only the newest (#112).</summary>
    private HashSet<(string Turn, string Change)> RevisingChanges => IsRunning
        ? (project().AgentThread?.Turns ?? []).Where(turn => turn.State == AgentTurnState.Running)
            .Select(turn => turn.Request.Aim).OfType<AgentAim>()
            .Where(aim => aim is { Kind: AgentAimKind.Change, TurnId: not null, ChangeId: not null })
            .Select(aim => (aim.TurnId!, aim.ChangeId!)).ToHashSet()
        : [];

    private static (string Turn, string Change) Key(AgentProposalChange entry) => (entry.Turn.Id, entry.Change.Id);

    internal void OpenChangeCard(AgentProposalChange entry, ChangeCardSource source)
    {
        var target = Key(entry);
        if (changeCard?.Cursor != target) { EndChangePreview(); ChangeUndoConfirmation = null; }
        changeCard = (target, source);
        Review(entry, false);
    }

    internal void OpenTimelineChangeCard(string changeId)
    {
        if (ReviewRows.FirstOrDefault(row => row.Change.Id == changeId) is { } row)
            OpenChangeCard(row.Entry, ChangeCardSource.Timeline);
    }

    internal void CloseChangeCard()
    {
        changeCard = null;
        cursor = null;
        ChangeUndoConfirmation = null;
        EndChangePreview();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void StepChangeCard(int offset)
    {
        if (changeCard is not { } card) return;
        var rows = card.Source == ChangeCardSource.Changes ? VisibleReviewRows : ReviewRows.Where(row => card.Source switch
        {
            ChangeCardSource.NeedsYou => row.State == AgentReviewState.NeedsYou || Key(row.Entry) == card.Cursor,
            ChangeCardSource.Turn => row.Entry.Turn.Id == card.Cursor.Turn,
            ChangeCardSource.Timeline => ReviewChanges.Any(entry => Key(entry) == Key(row.Entry)) || Key(row.Entry) == card.Cursor,
            _ => true,
        }).ToArray();
        var index = Array.FindIndex(rows, row => Key(row.Entry) == card.Cursor);
        if (index >= 0 && index + offset >= 0 && index + offset < rows.Length) OpenChangeCard(rows[index + offset].Entry, card.Source);
    }

    internal string? KeepCardReason(ReviewRow row) => CardEditReason(row.Entry.Turn.Id, row.Change.Id) ?? (row.State switch
    {
        AgentReviewState.Kept => "You already kept this change.", AgentReviewState.Undone => "This change is undone.", _ => null,
    });

    internal void KeepChangeCard(ReviewRow row)
    {
        if (KeepCardReason(row) is not null) return;
        var waiting = ReviewRows.Where(item => item.State == AgentReviewState.NeedsYou).ToArray();
        var index = Array.FindIndex(waiting, item => Key(item.Entry) == Key(row.Entry));
        KeepReviewRow(row);
        var remaining = ReviewRows.Where(item => item.State == AgentReviewState.NeedsYou).ToArray();
        if (index < 0 || remaining.Length == 0) CloseChangeCard();
        else if (!remaining.Any(item => Key(item.Entry) == Key(row.Entry)))
            OpenChangeCard(remaining[Math.Min(index, remaining.Length - 1)].Entry,
                changeCard?.Source == ChangeCardSource.Changes ? ChangeCardSource.Changes : ChangeCardSource.NeedsYou);
    }

    /// <summary>Core's Before/After span, given the version that plays and the project before the change (its checkpoint), so a
    /// deleted item plays where it was.</summary>
    internal (double Start, double End) ChangePreviewSpan(AgentProposalChange entry, RenderTimeline timeline, string? clipId)
    {
        var current = project();
        Project? checkpoint = null;
        try { checkpoint = AgentTurns.Undo(current, AgentTurns.PlanUndo(current, entry.Turn.Id, entry.Change.Id)); }
        catch (Exception exception) when (exception is AgentTurnException or InvalidOperationException) { }
        return AgentChangeContext.PreviewSpan(entry.Change, ComparingBefore ? checkpoint ?? current : current, timeline, clipId, checkpoint);
    }

    internal string? ReviseCardReason(ReviewRow row)
    {
        var undo = UndoAction(row.Entry.Turn.Id, row.Change.Id);
        if (undo.Reason is not null) return undo.Reason;
        if (AgentTurns.RevisionClipId(row.Change, project()) is null) return AgentTurns.OlderRevisionReason;
        return undo.Confirmed ? "A later edit overlaps this change." : null;
    }

    internal void ReviseChangeCard(ReviewRow row)
    {
        if (ReviseCardReason(row) is not null) return;
        SetAim(AgentAim.Change(row.Entry.Turn.Id, row.Change.Id));
        ChangeComposerRequested?.Invoke();
    }

    internal void UndoChangeCard(ReviewRow row)
    {
        var undo = UndoAction(row.Entry.Turn.Id, row.Change.Id);
        if (undo.Plan is not { } plan) return;
        EndChangePreview();
        if (undo.Confirmed) { ChangeUndoConfirmation = plan; Changed?.Invoke(this, EventArgs.Empty); }
        else UndoReviewed(plan);
    }

    internal void ResolveChangeUndo(bool confirm)
    {
        var displayed = ChangeUndoConfirmation;
        if (confirm && displayed is not null && UndoAction(displayed.TurnId, displayed.ChangeId).Plan is { } refreshed && !refreshed.Matches(displayed))
        {
            ChangeUndoConfirmation = refreshed;
            Changed?.Invoke(this, EventArgs.Empty);
            return;
        }
        ChangeUndoConfirmation = null;
        if (confirm && displayed is not null) UndoReviewed(displayed);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    internal string? ChangeCompareReason(ReviewRow row)
    {
        if (PlaybackReason() is { } reason) return reason;
        try
        {
            return AgentTurns.PlanUndo(project(), row.Entry.Turn.Id, row.Change.Id).RequiresConfirmation
                ? "This change can't be compared on its own." : null;
        }
        catch (AgentTurnException) { return "This change can't be compared on its own."; }
    }

    internal void CompareChangeCard(ReviewRow row)
    {
        if (ChangeCompareReason(row) is not null) return;
        ComparingBefore = !ChangeShowingBefore;
        changePreview = Key(row.Entry);
        beforeSource = beforeProject = null;
        Changed?.Invoke(this, EventArgs.Empty);
        ChangePreviewRequested?.Invoke(row.Entry);
    }

    private void EndChangePreview()
    {
        if (changePreview is null) return;
        changePreview = null;
        ComparingBefore = false;
        beforeSource = beforeProject = null;
        ChangePreviewEnded?.Invoke();
    }

    internal bool HandleChangeKey(string key, object? focusedElement = null, bool isRepeat = false)
    {
        if (InputState.IsTextFocus(focusedElement) || OpenChange is not { } row) return false;
        if (isRepeat && key is not ("up" or "down")) return true;
        switch (key)
        {
            case "k": KeepChangeCard(row); break;
            case "r": ReviseChangeCard(row); break;
            case "x": UndoChangeCard(row); break;
            case "\\": CompareChangeCard(row); break;
            case "up": StepChangeCard(-1); break;
            case "down": StepChangeCard(1); break;
            case "escape": CloseChangeCard(); break;
            default: return false;
        }
        return true;
    }
}
