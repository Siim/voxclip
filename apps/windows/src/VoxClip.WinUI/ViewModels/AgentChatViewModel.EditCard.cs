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
    private string? showingAlternateId;
    /// <summary>The open card whose wait for a turn was last announced (#114 W2).</summary>
    private (string Turn, string Change)? announcedHold;
    private string? changePreviewAlternateId;
    internal ReviewRow? OpenChange => ReviewRows.FirstOrDefault(row => changeCard?.Cursor == Key(row.Entry));
    internal AgentTurns.UndoPlan? ChangeUndoConfirmation { get; private set; }
    internal bool ChangeShowingBefore => changePreview is not null && ComparingBefore;
    internal string? PreviewAlternateId => changePreviewAlternateId;
    internal bool UsesTemporaryPreview => ComparingBefore || changePreviewAlternateId is not null;
    internal event Action? ChangeComposerRequested;
    internal event Action? ChangePreviewEnded;
    internal event Action<AgentProposalChange>? ChangePreviewRequested;

    private (string Turn, string Change)? RevisingChange => IsRunning &&
        project().AgentThread?.Turns.LastOrDefault()?.Request.Aim is { Kind: AgentAimKind.Change, TurnId: { } turn, ChangeId: { } change }
            ? (turn, change) : null;

    private static (string Turn, string Change) Key(AgentProposalChange entry) => (entry.Turn.Id, entry.Change.Id);

    internal AgentChangeAlternate? ActiveAlternate(ReviewRow row)
    {
        if (row.Change.Alternates is not { Count: > 1 } alternates) return null;
        if (changeCard?.Cursor == Key(row.Entry) && showingAlternateId is { } id &&
            alternates.FirstOrDefault(item => item.Id == id) is { } matched) return matched;
        if (row.Change.ChosenAlternate is { } chosen &&
            alternates.FirstOrDefault(item => item.Id == chosen) is { } applied) return applied;
        return alternates[0];
    }

    internal string? ActiveAlternateId(ReviewRow row) => ActiveAlternate(row)?.Id;

    internal string? CardCheckReason(ReviewRow row) =>
        row.Change.HasAlternates ? ActiveAlternate(row)?.Check : row.Change.Check;

    internal string KeepCardTitle(ReviewRow row) => ActiveAlternate(row) is { } alt ? $"Keep {alt.Id}  K" : "Keep  K";
    internal string KeepCardSpoken(ReviewRow row) => ActiveAlternate(row) is { } alt ? $"Keep {alt.Id}, K" : "Keep, K";
    internal static string VersionSpoken(AgentChangeAlternate alt, int total) => $"Version {alt.Id} of {total}, {alt.Label}";

    internal void OpenChangeCard(AgentProposalChange entry, ChangeCardSource source)
    {
        var target = Key(entry);
        EndChangePreview();
        if (changeCard?.Cursor != target) ChangeUndoConfirmation = null;
        changeCard = (target, source);
        showingAlternateId = entry.Change.ChosenAlternate ?? entry.Change.Alternates?.FirstOrDefault()?.Id;
        Review(entry, false);
        AnnounceCardHold();
    }

    internal void OpenTimelineChangeCard(string changeId)
    {
        if (ReviewRows.FirstOrDefault(row => row.Change.Id == changeId) is { } row)
            OpenChangeCard(row.Entry, ChangeCardSource.Timeline);
    }

    internal void CloseChangeCard()
    {
        changeCard = null;
        announcedHold = null;
        showingAlternateId = null;
        cursor = null;
        ChangeUndoConfirmation = null;
        EndChangePreview();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Why the open card waits for a turn: its row is being revised, or its versions' turn can still publish.</summary>
    internal string? CardWaitReason(ReviewRow row) => VersionWaitReason(row) ?? RevisionWaitReason(row.Entry.Turn.Id, row.Change.Id);

    /// <summary>Says once that the open card waits for a turn when it starts to, and not again while it stays held. The
    /// inline reason stays on the card (#114 W2).</summary>
    internal void AnnounceCardHold()
    {
        var held = OpenChange is { } row && CardWaitReason(row) is not null ? Key(row.Entry) : ((string Turn, string Change)?)null;
        if (held == announcedHold) return;
        announcedHold = held;
        if (held is not null) Announced?.Invoke(this, new(AgentTurns.WaitForTurn, "chat.change.wait"));
    }

    /// <summary>While the row's turn can still publish (running, or parked on a question), its versions can't be chosen:
    /// its next save would bring the others back (#114 S6). The pills and Keep stay visible, disabled with this reason.</summary>
    internal string? VersionWaitReason(ReviewRow row) =>
        !row.Change.HasAlternates ? null
        : PublishingTurnId == row.Entry.Turn.Id ? AgentTurns.WaitForTurn
        : RevisionWaitReason(row.Entry.Turn.Id, row.Change.Id);

    internal void SelectChangeAlternate(ReviewRow row, string alternateId)
    {
        if (row.Change.Alternates is not { Count: > 1 } alternates) return;
        if (alternates.FirstOrDefault(item => item.Id == alternateId) is not { } alt) return;
        if (VersionWaitReason(row) is { } wait)
        {
            Announced?.Invoke(this, new(wait, "chat.change.version"));
            return;
        }
        showingAlternateId = alternateId;
        Announced?.Invoke(this, new(VersionSpoken(alt, alternates.Count), "chat.change.version"));
        if (ChangeCompareReason(row) is null)
        {
            ComparingBefore = false;
            changePreview = Key(row.Entry);
            changePreviewAlternateId = alternateId != row.Change.ChosenAlternate ? alternateId : null;
            beforeSource = beforeProject = null;
            previewKey = null;
            Changed?.Invoke(this, EventArgs.Empty);
            ChangePreviewRequested?.Invoke(row.Entry);
        }
        else if (changePreview == Key(row.Entry))
        {
            EndChangePreview();
            Changed?.Invoke(this, EventArgs.Empty);
        }
        else
        {
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }

    /// <summary>False when there is nothing to cycle, or cycling waits for a turn (#114 B5): Tab then stays focus
    /// traversal.</summary>
    internal bool CycleChangeAlternate(ReviewRow row)
    {
        if (row.Change.Alternates is not { Count: > 1 } alternates || VersionWaitReason(row) is not null) return false;
        var current = ActiveAlternateId(row) ?? alternates[0].Id;
        var index = alternates.ToList().FindIndex(item => item.Id == current);
        var next = alternates[(index < 0 ? 0 : index + 1) % alternates.Count];
        SelectChangeAlternate(row, next.Id);
        return true;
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

    internal string? KeepCardReason(ReviewRow row)
    {
        if (RevisionWaitReason(row.Entry.Turn.Id, row.Change.Id) is { } revising) return revising;
        if (EditReason is { } edit) return edit;
        if (row.State == AgentReviewState.Undone) return "This change is undone.";
        if (row.Change.HasAlternates)
        {
            if (VersionWaitReason(row) is { } wait) return wait;
            if (ActiveAlternateId(row) is { } altId && altId != row.Change.ChosenAlternate)
            {
                try
                {
                    if (AgentTurns.PlanUndo(project(), row.Entry.Turn.Id, row.Change.Id).RequiresConfirmation)
                        return "A later edit overlaps this change.";
                }
                catch (AgentTurnException) { return "A later edit overlaps this change."; }
            }
            return null;
        }
        return row.State == AgentReviewState.Kept ? "You already kept this change." : null;
    }

    internal void KeepChangeCard(ReviewRow row)
    {
        if (KeepCardReason(row) is not null)
        {
            if (CardWaitReason(row) is { } wait) Announced?.Invoke(this, new(wait, "chat.change.wait"));
            return;
        }
        var waiting = ReviewRows.Where(item => item.State == AgentReviewState.NeedsYou).ToArray();
        var index = Array.FindIndex(waiting, item => Key(item.Entry) == Key(row.Entry));
        if (row.Change.HasAlternates && ActiveAlternateId(row) is { } altId)
            KeepAlternateRow(row, altId);
        else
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
        var effectiveChange = entry.Change;
        var afterProject = current;
        var activeId = changePreviewAlternateId ?? (changeCard?.Cursor == Key(entry) ? showingAlternateId : null);
        if (activeId is not null && entry.Change.Alternates?.FirstOrDefault(item => item.Id == activeId) is { } alt)
        {
            effectiveChange = entry.Change with { Patch = alt.Patch };
            if (!ComparingBefore && activeId != entry.Change.ChosenAlternate)
            {
                try { afterProject = AgentTurns.PreviewAlternate(current, entry.Turn.Id, entry.Change.Id, activeId); }
                catch (Exception exception) when (exception is AgentTurnException or InvalidOperationException) { }
            }
        }
        return AgentChangeContext.PreviewSpan(effectiveChange, ComparingBefore ? checkpoint ?? current : afterProject, timeline, clipId, checkpoint);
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
        if (WaitsForRevision(row.Entry.Turn.Id, row.Change.Id)) return;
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
        // UndoReviewed asks the gate too: a row held since the confirmation opened stays as it is (#114 W1).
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
        var altId = ActiveAlternateId(row);
        if (ChangeCompareReason(row) is not null) return;
        var nextBefore = !ChangeShowingBefore || changePreview != Key(row.Entry);
        ComparingBefore = nextBefore;
        changePreview = Key(row.Entry);
        changePreviewAlternateId = !nextBefore && altId is not null && altId != row.Change.ChosenAlternate ? altId : null;
        beforeSource = beforeProject = null;
        previewKey = null;
        Changed?.Invoke(this, EventArgs.Empty);
        ChangePreviewRequested?.Invoke(row.Entry);
    }

    internal void ClearTemporaryPreview()
    {
        changePreview = null;
        changePreviewAlternateId = null;
        ComparingBefore = false;
        beforeSource = beforeProject = null;
        previewKey = null;
    }

    private void EndChangePreview()
    {
        if (changePreview is null && changePreviewAlternateId is null && !ComparingBefore) return;
        ClearTemporaryPreview();
        ChangePreviewEnded?.Invoke();
    }

    internal bool HandleChangeKey(string key, object? focusedElement = null, bool isRepeat = false, bool focusInCard = false)
    {
        if (InputState.IsTextFocus(focusedElement) || OpenChange is not { } row) return false;
        if (key == "tab")
        {
            if (!focusInCard || !row.Change.HasAlternates || VersionWaitReason(row) is not null) return false;
            return isRepeat || CycleChangeAlternate(row);
        }
        if (isRepeat && key is not ("up" or "down"))
            return key is "k" or "r" or "x" or "\\" or "escape";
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
