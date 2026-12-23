using System.Globalization;
using VoxClip.App.Controls;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;

namespace VoxClip.App.ViewModels;

internal sealed partial class AgentChatViewModel
{
    internal enum ChangeCardSource { NeedsYou, Changes, Turn, Timeline }
    private ((string Turn, string Change) Cursor, ChangeCardSource Source)? changeCard;
    private (string Turn, string Change)? changePreview;
    private string? showingAlternateId;
    private string? changePreviewAlternateId;
    internal ReviewRow? OpenChange => ReviewRows.FirstOrDefault(row => changeCard?.Cursor == Key(row.Entry));
    internal AgentTurns.UndoPlan? ChangeUndoConfirmation { get; private set; }
    internal bool ChangeShowingBefore => changePreview is not null && ComparingBefore;
    internal string? PreviewAlternateId => changePreviewAlternateId;
    internal bool UsesTemporaryPreview => ComparingBefore || changePreviewAlternateId is not null;
    internal event Action? ChangeComposerRequested;
    internal event Action<ChangeCardSource, string, string>? ChangeClosed;
    internal int ChangeFocusRequest { get; private set; }
    internal event Action? ChangePreviewEnded;
    internal event Action<AgentProposalChange>? ChangePreviewRequested;
    private PaidVersionService? paidVersions;
    internal PaidVersionService PaidVersions => paidVersions ??= new(this);

    /// <summary>The changes a Revise is working on: the aims of the requests the session is checking or running, on any clip,
    /// never a previous turn's (#114 Z11, R8; #112).</summary>
    private HashSet<(string Turn, string Change)> RevisingChanges => IsRunning && session is { } current
        ? current.WorkingAims.Where(aim => aim is { Kind: AgentAimKind.Change, TurnId: not null, ChangeId: not null })
            .Select(aim => (aim.TurnId!, aim.ChangeId!)).ToHashSet()
        : [];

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

    internal AgentChangeContext SelectedContext(ReviewRow row)
    {
        var current = project();
        var change = row.Change;
        if (ActiveAlternate(row) is { } alternate)
        {
            change = change with { Patch = alternate.Patch };
            if (alternate.Id != change.ChosenAlternate)
            {
                try { current = AgentTurns.PreviewAlternate(current, row.Entry.Turn.Id, change.Id, alternate.Id); }
                catch (Exception exception) when (exception is AgentTurnException or InvalidOperationException) { }
            }
        }
        return AgentChangeContext.Build(change, current);
    }

    internal string? ChangePlaybackLabel => OpenChange is not { } row ? null : ComparingBefore ? "Before" :
        changePreviewAlternateId is { } version ? $"Preview {version}" : StoredLabel(row);

    internal static string StoredLabel(ReviewRow row)
    {
        if (row.State == AgentReviewState.Undone) return "Undone";
        var stored = row.Change.ChosenAlternate;
        var state = row.State == AgentReviewState.Kept ? "Kept" : stored is null ? "Proposed" : "Provisional";
        return stored is null ? state : $"{state} {stored}";
    }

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
        ShowChanges = false;
        ChangeFocusRequest++;
        Review(entry, false);
    }

    internal void OpenTimelineChangeCard(string changeId)
    {
        if (ReviewRows.FirstOrDefault(row => row.Change.Id == changeId) is { } row)
            OpenChangeCard(row.Entry, ChangeCardSource.Timeline);
    }

    internal void CloseChangeCard()
    {
        var closing = changeCard;
        changeCard = null;
        showingAlternateId = null;
        cursor = null;
        ChangeUndoConfirmation = null;
        EndChangePreview();
        if (closing?.Source is ChangeCardSource.Changes or ChangeCardSource.NeedsYou)
        {
            if (ReviewRows.Any(row => Key(row.Entry) == closing.Value.Cursor && row.State is AgentReviewState.Kept or AgentReviewState.Undone))
                ReviewDoneOpen = true;
            ShowChanges = true;
        }
        Changed?.Invoke(this, EventArgs.Empty);
        if (closing is { } origin) ChangeClosed?.Invoke(origin.Source, origin.Cursor.Turn, origin.Cursor.Change);
    }

    internal void SelectChangeAlternate(ReviewRow row, string alternateId)
    {
        if (row.Change.Alternates is not { Count: > 1 } alternates) return;
        if (alternates.FirstOrDefault(item => item.Id == alternateId) is not { } alt) return;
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

    /// <summary>False when there is nothing to cycle: Tab then stays focus traversal.</summary>
    internal bool CycleChangeAlternate(ReviewRow row)
    {
        if (row.Change.Alternates is not { Count: > 1 } alternates) return false;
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
        if (CardEditReason(row.Entry.Turn.Id, row.Change.Id) is { } reason) return reason;
        if (row.State == AgentReviewState.Undone) return "This change is undone.";
        if (UnboundKeepReason(row) is { } generateFirst) return generateFirst;
        if (row.Change.HasAlternates)
        {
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
        if (KeepCardReason(row) is not null) return;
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
        // The plan was rechecked above. UndoReviewed also waits while a turn can still publish, so a turn that started or is
        // being checked since the confirmation opened leaves the row as it is (#114 W1).
        if (confirm && displayed is not null) UndoReviewed(displayed);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    internal string? UnboundPreviewReason(ReviewRow row) =>
        ActiveAlternate(row) is { OfferId: { } offerId, HasBoundPatch: false } ? LaterReason(offerId) ?? ChangeCardPresentation.GenerateFirstReason : null;

    internal string? UnboundKeepReason(ReviewRow row) =>
        ActiveAlternate(row) is { OfferId: { } offerId, HasBoundPatch: false } ? LaterReason(offerId) ?? ChangeCardPresentation.KeepFirstReason : null;

    internal string? ChangeCycleReason(ReviewRow row)
    {
        if (PlaybackReason() is { } reason) return reason;
        try
        {
            return AgentTurns.PlanUndo(project(), row.Entry.Turn.Id, row.Change.Id).RequiresConfirmation
                ? "This change can't be compared on its own." : null;
        }
        catch (AgentTurnException) { return "This change can't be compared on its own."; }
    }

    internal string? ChangeCompareReason(ReviewRow row) => UnboundPreviewReason(row) ?? ChangeCycleReason(row);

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
            if (!focusInCard || !row.Change.HasAlternates || ChangeCycleReason(row) is not null) return false;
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

    internal string VersionRowText(ReviewRow row, AgentChangeAlternate alt)
    {
        if (alt.HasBoundPatch || alt.OfferId is null) return alt.Label;
        var offer = row.Entry.Turn.Offers.FirstOrDefault(item => item.Id == alt.OfferId);
        if (offer is null || !decimal.TryParse(offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var usd))
            return alt.Label;
        return alt.Label + " · " + ChangeCardPresentation.VersionPriceSuffix(offer.Kind == AgentOfferKind.Revoice, usd);
    }

    /// <summary>Why an unbought version of a change can't be generated, heard, kept or bought in this release. One already
    /// bought can still be placed. Null for any other offer.</summary>
    private string? LaterReason(string offerId) =>
        !AgentPaidVersions.GenerationEnabled && FindOffer(offerId) is { State: not AgentOfferState.Bought } &&
        project().AgentThread!.Turns.Any(turn => turn.Changes.Any(change => change.Alternates?.Any(alternate => alternate.OfferId == offerId) == true))
            ? AgentPaidVersions.LaterReason : null;

    internal string? OfferBlockedReason(string turnId, string changeId, AgentOffer offer)
    {
        if (LaterReason(offer.Id) is { } later) return later;
        if (WorkspaceEditor is { IsReadOnly: true }) return "This video is read-only.";
        if (CardEditReason(turnId, changeId) is { } busy) return busy;
        if (ReceiptRoomReason is { } full) return full;
        if (offer.Kind is AgentOfferKind.Revoice or AgentOfferKind.GenerateMusic && !PaidVersions.HasElevenKey())
            return "Add an ElevenLabs key to generate this version.";
        if (offer.Kind == AgentOfferKind.Revoice && !PaidVersions.VoiceLabRewriteEnabled())
            return "Turn on Voice Lab Rewrite to generate this version.";
        if (offer.Kind == AgentOfferKind.Revoice && !PaidVersions.HasVerifiedVoice())
            return "Verify a voice before generating this version.";
        return null;
    }

    internal ChangeCardPresentation.CardOfferAction? CardOffer(ReviewRow row)
    {
        if (ActiveAlternate(row) is not { OfferId: { } offerId, HasBoundPatch: false }) return null;
        var offer = row.Entry.Turn.Offers.FirstOrDefault(item => item.Id == offerId);
        if (offer is null || !decimal.TryParse(offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var price))
            return null;
        var budget = VideoBudget;
        var bought = offer.State == AgentOfferState.Bought;
        var blocked = bought ? null : OfferBlockedReason(row.Entry.Turn.Id, row.Change.Id, offer);
        var assetReady = offer.AssetId is { Length: > 0 } asset && (offer.Kind == AgentOfferKind.Revoice
            ? PaidVersions.Takes.Saved(asset) is not null
            : PaidVersions.Music.TryPending(asset, out _));
        return ChangeCardPresentation.OfferAction(true, bought, PaidVersions.IsGenerating(offerId), offer.Kind == AgentOfferKind.Revoice,
            price, blocked, budget?.Remaining, budget is null ? null : budget.Cap, CanRaiseCap, assetReady, PaidVersions.Notice);
    }
}
