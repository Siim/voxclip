using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed partial class RewriteSession
{
    private (int First, int Last) takeReviewRange;

    internal sealed class Finish(SavedRewriteProposalStore? drafts, SavedRewriteProposalStore? paid, SavedRewriteProposal? review,
        string? clip, string scope, string scopeKey, Func<RewriteSession?> reopen, bool isFinished, bool wholeClip)
    {
        private WeakReference<RewriteSession>? reopened;
        private Func<RewriteSession, bool>? matchesReview;
        private SavedRewriteProposal? postFinishDraft;
        private readonly SavedRewriteProposalStore? snapshotStore = review is { PatchTakes: > 0 } ? paid : drafts;
        private SavedRewriteProposal? undoSnapshot;
        private RewriteSession? retainedTakes;
        private (RewriteGeneration Window, RewriteGeneration.FinishSelection Selection)[]? retainedSelections;
        private WeakReference<RewriteSession>? openedRemainder;
        private Func<RewriteSession, bool>? matchesRemainder;

        internal bool HasChangedOpenReview => reopened?.TryGetTarget(out var session) == true && session.IsOpen &&
            matchesReview?.Invoke(session) == false;

        internal void Complete(Project project, SavedRewriteProposal? remainder = null)
        {
            isFinished = true;
            if (remainder is not null) postFinishDraft = remainder;
            else RememberPostFinishDraft(project, review);
        }

        internal void RetainTakes(RewriteSession session, IReadOnlyList<RewriteGeneration> unusedWindows)
        {
            retainedTakes = session;
            retainedSelections = session.generationWindows.Select(window => (window, window.ReviewedSelection)).ToArray();
            session.SuspendTakeReview();
            foreach (var window in unusedWindows) window.ReleaseJournalClaims();
        }

        internal void ReleaseTakes()
        {
            if (retainedTakes is { IsOpen: false, Generation: not null } session) session.DisposeCore();
            retainedTakes = null;
            retainedSelections = null;
        }

        internal bool AssociateFinishedRemainder(RewriteSession session, SavedRewriteProposal saved)
        {
            if (retainedTakes is null || !SavedRewriteProposalStore.IsSameSnapshot(postFinishDraft, saved)) return false;
            openedRemainder = new(session);
            matchesRemainder = session.CaptureReviewMatch();
            return true;
        }

        internal void PrepareUndo(EditorViewModel editor, Project project)
        {
            if (!isFinished || editor.HasDifferentWholeClipFinish(scopeKey, this) || !CanResumeTakes(project) ||
                openedRemainder is null || !openedRemainder.TryGetTarget(out var session) || !session.IsOpen ||
                session.HasSessionTakes || session.IsGeneratingBatch || session.applyingBatch || session.WholeClipBusy ||
                session.IsProposing || session.Reasking is not null || session.threads.Count != 0 || matchesRemainder?.Invoke(session) != true ||
                !SavedRewriteProposalStore.IsSameSnapshot(postFinishDraft, drafts?.Load(editor.Project, DateTimeOffset.UtcNow, includeSetAside: true))) return;
            session.suppressProposalWrite = true;
            session.Dispose();
        }

        private void RememberPostFinishDraft(Project project, SavedRewriteProposal? expected)
        {
            var current = drafts?.Load(project, DateTimeOffset.UtcNow, includeSetAside: wholeClip);
            postFinishDraft = expected is not null && current?.DraftId == expected.DraftId ? current : null;
        }

        internal void Restore(EditorViewModel editor)
        {
            if (!isFinished || editor.HasDifferentWholeClipFinish(scopeKey, this)) return;
            reopened = null;
            undoSnapshot = null;
            if (snapshotStore is not null)
            {
                try
                {
                    var now = DateTimeOffset.UtcNow;
                    if (drafts?.Load(editor.Project, now, includeSetAside: true) is { } current &&
                        !SavedRewriteProposalStore.IsSameSnapshot(postFinishDraft, current)) return;
                    if (paid?.Load(editor.Project, now, includeSetAside: true) is { Changes.Count: > 0 } paidReview &&
                        (review is null || paidReview.DraftId != review.DraftId)) return;
                    if (review is not null)
                    {
                        snapshotStore.Save(review, now);
                        undoSnapshot = snapshotStore.Load(editor.Project, now, includeSetAside: true);
                    }
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                { UiError.WriteFailure(error, "Rewrite finish undo"); }
                editor.RewriteFinishDraftChanged();
            }
            if (!TryReopen(editor) && wholeClip) editor.DeferWholeClipFinish(scopeKey, this);
        }

        internal bool TryReopen(EditorViewModel editor)
        {
            if (editor.HasOpenRewrite || editor.Busy || editor.IsLeaving || editor.IsReadOnly ||
                editor.Project.Edits.ActiveClipId != clip && !editor.SetScope(clip) ||
                (ResumeTakes(editor.Project) ?? reopen()) is not { } session) return false;
            editor.ForgetDeferredWholeClipFinish(scopeKey, this);
            editor.RevealRewriteFromUndo(session, scope);
            TrackReopenedReview(session);
            return true;
        }

        internal bool AssociateRestoredReview(RewriteSession session, SavedRewriteProposal saved)
        {
            if (!SavedRewriteProposalStore.IsSameSnapshot(undoSnapshot, saved)) return false;
            TrackReopenedReview(session);
            return true;
        }

        private void TrackReopenedReview(RewriteSession session)
        {
            reopened = new(session);
            matchesReview = session.CaptureReviewMatch();
        }

        private bool CanResumeTakes(Project project) => retainedTakes is { IsOpen: false, Generation: not null } session &&
            ProjectVoiceTakeIdentity.IdentityKey(project, session.identityScope, session.identityClipId) == session.voiceIdentity;

        private RewriteSession? ResumeTakes(Project project)
        {
            if (!CanResumeTakes(project) || retainedTakes is not { } session) return null;
            if (retainedSelections is { } selections && selections.Select(item => item.Window).SequenceEqual(session.generationWindows))
                foreach (var (window, selection) in selections) window.RestoreFinishSelection(selection);
            session.ResumeTakeReview(project, undoSnapshot);
            return session;
        }

        internal void PrepareRedo()
        {
            if (reopened is null || !reopened.TryGetTarget(out var session) || !session.IsOpen) return;
            session.suppressProposalWrite = true;
            if (ReferenceEquals(retainedTakes, session)) session.SuspendTakeReview();
        }

        internal void Reapply(EditorViewModel editor)
        {
            if (!isFinished) return;
            editor.ForgetDeferredWholeClipFinish(scopeKey, this);
            if (reopened?.TryGetTarget(out var session) == true && session.IsOpen) session.Dispose();
            if (undoSnapshot is null || snapshotStore is null) return;
            try
            {
                var now = DateTimeOffset.UtcNow;
                if (snapshotStore.Load(editor.Project, now, includeSetAside: true) is { } current &&
                    current.DraftId == undoSnapshot.DraftId && current.SavedAt == undoSnapshot.SavedAt)
                {
                    if (!ReferenceEquals(snapshotStore, drafts)) snapshotStore.DiscardWording(now);
                    else if (postFinishDraft is null) snapshotStore.Remove();
                    else
                    {
                        snapshotStore.Save(postFinishDraft, now);
                        RememberPostFinishDraft(editor.Project, postFinishDraft);
                    }
                }
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            { UiError.WriteFailure(error, "Rewrite finish redo"); }
            editor.RewriteFinishDraftChanged();
        }
    }

    private void SuspendTakeReview()
    {
        takeReviewRange = (Editor.RewriteStart, Editor.RewriteEnd);
        IsOpen = false;
        suppressProposalWrite = true;
        Changed -= SaveOnChanged;
        Editor.SelectionChanged -= GenerationSelectionChanged;
        Editor.Changed -= EditorChanged;
        Editor.PropertyChanged -= EditorPropertyChanged;
        _ = StopCandidatesAsync();
        Editor.SetRewriteRange(-1, -1);
        Editor.RewriteClosed(this);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void ResumeTakeReview(Project project, SavedRewriteProposal? saved)
    {
        Project = project;
        IsOpen = true;
        suppressProposalWrite = false;
        restoredProposal = saved is { PatchTakes: > 0 } ? saved : null;
        ownsSavedProposal = restoredProposal is not null;
        Changed += SaveOnChanged;
        Editor.SetRewriteRange(takeReviewRange.First, takeReviewRange.Last);
        Editor.SelectionChanged += GenerationSelectionChanged;
        Editor.Changed += EditorChanged;
        Editor.PropertyChanged += EditorPropertyChanged;
        Editor.RewriteOpened(this);
    }

    private Func<RewriteSession, bool> CaptureReviewMatch()
    {
        var version = ProposalRevision;
        var wording = NewWords;
        var changes = changeStates.ToArray();
        var kept = fitKept.ToHashSet();
        var overrides = priceOverrides.ToHashSet();
        var phrases = wordings.ToArray();
        var typed = ownWords.ToArray();
        var replies = threads.ToArray();
        var takeSelections = MeaningfulTakeSelections(this).ToArray();
        var whole = (SelectedWholeClipIntent, WholeClipVoice, WholeClipReview);
        return session => session.ProposalRevision == version && session.NewWords == wording &&
            changes.SequenceEqual(session.changeStates) && kept.SetEquals(session.fitKept) && overrides.SetEquals(session.priceOverrides) &&
            phrases.SequenceEqual(session.wordings) && typed.SequenceEqual(session.ownWords) && replies.SequenceEqual(session.threads) &&
            takeSelections.SequenceEqual(MeaningfulTakeSelections(session)) &&
            whole == (session.SelectedWholeClipIntent, session.WholeClipVoice, session.WholeClipReview);

        static IEnumerable<(int Index, RewriteGeneration.FinishSelection Selection)> MeaningfulTakeSelections(RewriteSession session) =>
            session.generationWindows.Select((window, index) => (Window: window, Index: index, Selection: window.ReviewedSelection))
                .Where(entry => entry.Selection != default || entry.Window.Rows.Count > 0)
                .Select(entry => (entry.Index, entry.Selection));
    }

    private Finish? CaptureFinish(Action<RewriteSession>? restoreWholeClip = null, bool isFinished = true)
    {
        var saved = takePlanReview is { Diff.Hunks.Count: > 0 } review ? CaptureReview(review) : null;
        if (saved is null && restoreWholeClip is null) return null;
        var editor = Editor;
        var clip = Scope.ClipId;
        var first = identityScope.First ?? 0;
        var last = identityScope.Last ?? first;
        var scope = requestedScope;
        var envelope = Envelope;
        var connector = Connector;
        var insertion = InsertionAfter;
        var catalog = prices;
        var checkConnector = connectorIsCurrent;
        var drafts = draftStore;
        var paid = proposalStore;
        var root = savedProposalRoot;
        var inputs = wordingInputs;
        return new(drafts, paid, saved, clip, LeaveNewWordsScope, SavedRewriteProposalStore.ScopeKey(identityScope, identityClipId), () =>
        {
            if (ProjectVoiceTakeIdentity.RewriteInputsKey(editor.Project, scope ?? RewriteScope.Selection(first, last),
                scope is null ? clip : null) != inputs) return null;
            var session = new RewriteSession(editor, first, last, envelope, connector, insertion, catalog,
                connectorIsCurrent: checkConnector, scope: scope, forClipId: clip);
            if (saved is not null && !session.RestoreProposal(saved)) { session.Dispose(); return null; }
            session.proposalStore = paid;
            session.draftStore = drafts;
            session.savedProposalRoot = root;
            if (saved is not null) session.ReadRecoverableTakes(saved);
            session.Changed += session.SaveOnChanged;
            restoreWholeClip?.Invoke(session);
            return session;
        }, isFinished, restoreWholeClip is not null);
    }
}
