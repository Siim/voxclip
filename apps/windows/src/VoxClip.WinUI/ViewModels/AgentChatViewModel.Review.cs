using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using System.Globalization;

namespace VoxClip.App.ViewModels;

internal sealed partial class AgentChatViewModel
{
    internal sealed record ReviewRow(AgentProposalChange Entry, AgentReviewState State, bool Revising = false)
    {
        internal AgentChange Change => Entry.Change;
        internal AgentReviewState DisplayState => Revising ? AgentReviewState.Revising : State;
        internal string KeptLabel => Change.ReviewVersion > 1 ? $"Kept · v{Change.ReviewVersion}" : "Kept";
        internal bool IsSafe => State == AgentReviewState.Applied && Change.Check is null;

        internal string AccessibilityName(string time, string marker)
        {
            var status = DisplayState switch
            {
                AgentReviewState.NeedsYou => "Needs you",
                AgentReviewState.Kept => KeptLabel,
                AgentReviewState.Undone => "Undone",
                AgentReviewState.Revising => "Revising…",
                _ => "Applied",
            };
            return string.Join(", ", new[] { time, Change.Label, status, marker == status ? null : marker, Change.Check }.OfType<string>());
        }
    }

    /// <summary>Whether the Changes tab is up, which hides the transcript and its passing line: the editor's line shows the
    /// restore warning meanwhile (r20 Z7).</summary>
    internal bool ShowChanges
    {
        get => showChanges;
        set
        {
            if (showChanges == value) return;
            showChanges = value;
            Changed?.Invoke(this, EventArgs.Empty);
            TranscriptToggled?.Invoke(this, EventArgs.Empty);
        }
    }
    private bool showChanges;

    /// <summary>Raised when the Changes tab hides or shows the transcript.</summary>
    internal event EventHandler? TranscriptToggled;
    internal ReviewRow[] ReviewRows
    {
        get
        {
            var revising = RevisingChanges;
            return (project().AgentThread?.Turns ?? []).SelectMany(turn => turn.Changes.Select(change =>
                new ReviewRow(new(turn, change), turn.ReviewState(change), revising.Contains((turn.Id, change.Id))))).ToArray();
        }
    }
    internal bool ReviewDoneOpen { get; set; }
    internal ReviewRow[] VisibleReviewRows
    {
        get
        {
            var rows = ReviewRows;
            return rows.Where(row => row.State == AgentReviewState.NeedsYou).Concat(rows.Where(row => row.IsSafe))
                .Concat(rows.Where(row => ReviewDoneOpen && row.State != AgentReviewState.NeedsYou && !row.IsSafe)).ToArray();
        }
    }
    /// <summary>The inbox count: the proposals waiting on the creator and the question cards they can answer now (#114 V7,
    /// #112).</summary>
    internal int NeedsYouCount => ReviewRows.Count(row => row.State == AgentReviewState.NeedsYou) + InboxQuestions.Count;

    /// <summary>The question cards the review inbox renders, one per question the creator can answer now (#114 V7, r17 R7).
    /// One the chat can't answer now, such as an answer waiting for Allow or held by Stop, stays in the transcript, disabled
    /// with its reason, and isn't listed here; a focused answer whose card leaves hands focus to the composer.</summary>
    internal IReadOnlyList<AgentChatActivity.OpenQuestion> InboxQuestions => AnswerableQuestions;
    internal string? ReviewClipTitle => project().Edits is { ActiveClipId: { } id } edits ? edits.Clips.FirstOrDefault(clip => clip.Id == id)?.Title : null;
    internal Func<AgentReviewLevel> ReadReviewLevel { get; set; } = () => AgentReviewLevel.Balanced;
    internal Action<AgentReviewLevel>? WriteReviewLevel { get; set; }

    internal bool IsOpenReviewRow(ReviewRow row) => cursor == (row.Entry.Turn.Id, row.Change.Id);
    internal void OpenReviewRow(ReviewRow row) => OpenChangeCard(row.Entry, ChangeCardSource.Changes);
    internal void KeepSafeReviewRows() => Edit("Keep safe changes", current => AgentTurns.KeepSafe(current, pinned: PinnedTurnIds));
    internal void KeepReviewRow(ReviewRow row) => Edit("Keep chat change", current => AgentTurns.KeepChange(current, row.Entry.Turn.Id, row.Change.Id, pinned: PinnedTurnIds),
        only: (row.Entry.Turn.Id, row.Change.Id));

    internal void KeepAlternateRow(ReviewRow row, string alternateId)
    {
        Edit($"Keep version {alternateId}",
            current => AgentTurns.ChooseAlternate(current, row.Entry.Turn.Id, row.Change.Id, alternateId, pinned: PinnedTurnIds),
            afterEdit: (_, _) => Announced?.Invoke(this, new($"You kept version {alternateId} of {row.Change.Label}.", "chat.change.keep")),
            only: (row.Entry.Turn.Id, row.Change.Id));
    }

    internal (string Time, string Marker) ReviewRowDetails(ReviewRow row)
    {
        var current = project();
        var state = EditingEngine.FromProject(current);
        var speech = row.Entry.SpeechSources(state).ToArray();
        var (scope, ghost) = row.Entry.Focus(current);
        double? time = null;
        if (speech.Length > 0 || ghost?.Item is not null)
        {
            var timeline = RenderCallerInputs.Timeline(current, scope);
            time = speech.Select(source => (double?)timeline.MapTime(source)).Min();
            if (ghost?.Item is not null)
            {
                var placed = ProposalGhost.SeekTime(ghost, ghost.Source, timeline, play: false);
                time = time is { } edited ? Math.Min(edited, placed) : placed;
            }
        }
        var label = time is { } anchor && double.IsFinite(anchor) ? $"{(int)anchor / 60}:{(int)anchor % 60:00}" : "All";
        var cut = row.Entry.CutSeconds(state);
        var marker = row.DisplayState switch
        {
            AgentReviewState.Kept when row.Change.OtherVersionCount > 0 =>
                row.Change.OtherVersionCount == 1 ? "1 other version" : $"{row.Change.OtherVersionCount} other versions",
            AgentReviewState.Kept => row.KeptLabel,
            AgentReviewState.Undone => "Undone",
            AgentReviewState.Revising => "Revising…",
            _ when row.Change.HasAlternates => $"{row.Change.Alternates!.Count} versions",
            _ when row.Change.ReviewVersion > 1 => $"v{row.Change.ReviewVersion}",
            _ when row.Change.Patch.Any(patch => patch.Path.StartsWith("/motionCues", StringComparison.Ordinal)) => "Zoom",
            _ when row.Change.Patch.Any(patch => patch.Path.StartsWith("/music", StringComparison.Ordinal)) => "Music",
            _ when row.Change.Patch.Any(patch => patch.Path.StartsWith("/clipEffects", StringComparison.Ordinal)) => "Effect",
            _ when cut > 0 => $"−{cut.ToString("0.0", CultureInfo.InvariantCulture)} s",
            AgentReviewState.NeedsYou => "Review",
            _ => "Applied"
        };
        return (label, marker);
    }

    private (string Turn, string Change)? cursor;
    private readonly Dictionary<string, string?> originalScopes = [];
    private Project? beforeSource;
    private Project? beforeProject;
    private (bool Before, (string Turn, string Change)? Change, string? Alternate)? previewKey;
    private (bool Before, (string Turn, string Change)? Change, string? Alternate) CurrentPreviewKey() => (ComparingBefore, changePreview, changePreviewAlternateId);
    internal bool ComparingBefore { get; private set; }
    internal bool Compact { get; private set; }
    internal AgentProposalChange[] ReviewChanges { get; private set; } = [];
    internal int ReviewIndex => Array.FindIndex(ReviewChanges, entry => cursor == (entry.Turn.Id, entry.Change.Id)) is >= 0 and var index
        ? index : Array.FindIndex(ReviewChanges, entry => entry.Turn.Id == ReviewChanges.LastOrDefault()?.Turn.Id);
    internal event Action<AgentProposalChange, bool>? ReviewRequested;
    internal Func<string?> PlaybackReason { get; set; } = () => null;

    private void RefreshReview(Project next)
    {
        if (ReferenceEquals(presentedProject, next)) return;
        var pending = (next.AgentThread?.Turns ?? []).Where(turn => turn.IsPending).Select(turn => turn.Id).ToHashSet();
        foreach (var id in originalScopes.Keys.Where(id => !pending.Contains(id)).ToArray()) originalScopes.Remove(id);
        foreach (var id in pending) originalScopes.TryAdd(id, presentedProject is null ? next.Edits.ActiveClipId : presentedProject.Edits.ActiveClipId);
        ReviewChanges = AgentProposalChange.Pending(next).ToArray();
        beforeSource = beforeProject = null;
        previewKey = null;
        if (pending.Count == 0 && changeCard is null) { ComparingBefore = false; changePreviewAlternateId = null; cursor = null; }
    }

    private bool chatVisible = true;

    internal bool SetLayout(bool visible, bool compact, bool viewerVisible)
    {
        var restorePreview = !viewerVisible && UsesTemporaryPreview;
        if (chatVisible == visible && Compact == (visible && compact) && !restorePreview) return false;
        chatVisible = visible;
        Compact = visible && compact;
        if (restorePreview) SetBefore(false); else Refresh();
        return restorePreview;
    }

    internal void StepReview(int offset)
    {
        var index = ReviewIndex + offset;
        if (index < 0 || index >= ReviewChanges.Length) return;
        if (changeCard is { } card) OpenChangeCard(ReviewChanges[index], card.Source);
        else Review(ReviewChanges[index], false);
    }

    internal void Review(AgentProposalChange entry, bool play)
    {
        if (play && PlaybackReason() is not null) return;
        cursor = (entry.Turn.Id, entry.Change.Id);
        ReviewRequested?.Invoke(entry, play);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    internal void PlayTurn(AgentTurn turn)
    {
        if (FirstAppliedChange(turn) is { } first) Review(new(turn, first), true);
    }

    internal static AgentChange? FirstAppliedChange(AgentTurn turn) => turn.Changes.FirstOrDefault(change => change.State == AgentChangeState.Applied);

    internal void KeepPending()
    {
        if (PendingCount > 1) KeepAll();
        else if (Turns.LastOrDefault(row => row.Turn.IsPending) is { } row) Keep(row.Turn.Id);
    }

    internal void UndoReviewed(AgentTurns.UndoPlan plan) => Edit("Undo turn", current => AgentTurns.Undo(current, plan, confirmed: true, pinned: PinnedTurnIds),
        only: plan.ChangeId is { } changeId ? (plan.TurnId, changeId) : null);

    internal bool IsSelectedPreview(Project? loaded) => loaded is not null && (UsesTemporaryPreview
        ? ReferenceEquals(loaded, beforeProject) && ReferenceEquals(project(), beforeSource) && previewKey == CurrentPreviewKey()
        : ReferenceEquals(loaded, project()));

    /// <summary>The viewer shows the After state: no Before or alternate preview is chosen or still installed.</summary>
    internal bool ShowsAfter(Project? loaded) => !UsesTemporaryPreview && loaded is not null && !ReferenceEquals(loaded, beforeProject);

    internal Project PreviewProject()
    {
        var current = project();
        if (!UsesTemporaryPreview) return current;
        var key = CurrentPreviewKey();
        if (ReferenceEquals(current, beforeSource) && beforeProject is not null && previewKey == key) return beforeProject;
        if (!ComparingBefore && changePreview is { } altChange && changePreviewAlternateId is { } altId)
        {
            var preview = AgentTurns.PreviewAlternate(current, altChange.Turn, altChange.Change, altId);
            var altScope = preview.Edits.Clips.Any(clip => clip.Id == current.Edits.ActiveClipId)
                ? current.Edits.ActiveClipId : preview.Edits.ActiveClipId;
            preview = preview with { Edits = preview.Edits with { ActiveClipId = altScope } };
            if (RenderCallerInputs.PlacementPlan(preview, altScope).Duration <= 0)
                throw new InvalidOperationException("That version preview is empty.");
            beforeSource = current;
            previewKey = key;
            return beforeProject = preview;
        }
        var earlier = current;
        var pending = (current.AgentThread?.Turns ?? []).Where(turn => turn.IsPending).ToArray();
        if (changePreview is { } selected)
            earlier = AgentTurns.Undo(earlier, AgentTurns.PlanUndo(earlier, selected.Turn, selected.Change));
        else
            foreach (var turn in pending.Reverse())
                if (earlier.AgentThread!.Turns.First(item => item.Id == turn.Id).IsPending)
                    earlier = AgentTurns.Undo(earlier, AgentTurns.PlanUndo(earlier, turn.Id), confirmed: true);
        bool Exists(string? id) => earlier.Edits.Clips.Any(clip => clip.Id == id);
        var original = pending.Length > 0 && originalScopes.TryGetValue(pending[0].Id, out var saved) ? saved : earlier.Edits.ActiveClipId;
        var scope = Exists(current.Edits.ActiveClipId) ? current.Edits.ActiveClipId : Exists(original) ? original : null;
        earlier = earlier with { Edits = earlier.Edits with { ActiveClipId = scope } };
        if (RenderCallerInputs.PlacementPlan(earlier, scope).Duration <= 0) throw new InvalidOperationException("The earlier preview is empty.");
        beforeSource = current;
        previewKey = key;
        return beforeProject = earlier;
    }

    internal void SetBefore(bool before)
    {
        EndChangePreview();
        ComparingBefore = before && PendingCount > 0;
        try { _ = PreviewProject(); }
        catch (InvalidOperationException)
        {
            ComparingBefore = false;
            SetNotice("The earlier preview is no longer available.");
        }
        Changed?.Invoke(this, EventArgs.Empty);
    }
}
