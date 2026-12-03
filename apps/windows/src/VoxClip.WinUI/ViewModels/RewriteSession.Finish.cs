using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed partial class RewriteSession
{
    internal sealed class Finish(SavedRewriteProposalStore? drafts, SavedRewriteProposal? review,
        string? clip, string scope, Func<RewriteSession?> reopen, bool isFinished)
    {
        private WeakReference<RewriteSession>? reopened;
        private Func<RewriteSession, bool>? matchesReview;
        private SavedRewriteProposal? postFinishDraft;

        internal bool HasChangedOpenReview => reopened?.TryGetTarget(out var session) == true && session.IsOpen &&
            matchesReview?.Invoke(session) == false;

        internal void Complete(Project project)
        {
            isFinished = true;
            RememberPostFinishDraft(project);
        }

        private void RememberPostFinishDraft(Project project) =>
            postFinishDraft = drafts?.Load(project, DateTimeOffset.UtcNow);

        internal void Restore(EditorViewModel editor)
        {
            if (!isFinished) return;
            reopened = null;
            if (review is not null && drafts is not null)
            {
                try
                {
                    var now = DateTimeOffset.UtcNow;
                    if (drafts.Load(editor.Project, now, includeSetAside: true) is { } current &&
                        (postFinishDraft is null || current.DraftId != postFinishDraft.DraftId || current.SavedAt != postFinishDraft.SavedAt)) return;
                    drafts.Save(review, now);
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                { UiError.WriteFailure(error, "Rewrite finish undo"); }
                editor.RewriteFinishDraftChanged();
            }
            if (editor.HasOpenRewrite || editor.Busy || editor.IsLeaving || editor.IsReadOnly ||
                editor.Project.Edits.ActiveClipId != clip && !editor.SetScope(clip) || reopen() is not { } session) return;
            reopened = new(session);
            editor.RevealRewriteFromUndo(session, scope);
            matchesReview = session.CaptureReviewMatch();
        }

        internal void Reapply(EditorViewModel editor)
        {
            if (!isFinished) return;
            if (reopened?.TryGetTarget(out var session) == true && session.IsOpen)
            {
                session.suppressProposalWrite = true;
                session.Dispose();
            }
            if (review is null || drafts is null) return;
            try
            {
                var now = DateTimeOffset.UtcNow;
                if (drafts.Load(editor.Project, now, includeSetAside: true) is { } current && current.DraftId == review.DraftId)
                {
                    if (postFinishDraft is null) drafts.Remove();
                    else
                    {
                        drafts.Save(postFinishDraft, now);
                        RememberPostFinishDraft(editor.Project);
                    }
                }
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            { UiError.WriteFailure(error, "Rewrite finish redo"); }
            editor.RewriteFinishDraftChanged();
        }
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
        var whole = (SelectedWholeClipIntent, WholeClipVoice, WholeClipReview);
        return session => session.ProposalRevision == version && session.NewWords == wording &&
            changes.SequenceEqual(session.changeStates) && kept.SetEquals(session.fitKept) && overrides.SetEquals(session.priceOverrides) &&
            phrases.SequenceEqual(session.wordings) && typed.SequenceEqual(session.ownWords) && replies.SequenceEqual(session.threads) &&
            whole == (session.SelectedWholeClipIntent, session.WholeClipVoice, session.WholeClipReview);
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
        return new(drafts, saved, clip, LeaveNewWordsScope, () =>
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
        }, isFinished);
    }
}
