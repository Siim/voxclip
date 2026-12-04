using System.Globalization;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed record UnappliedRewriteNotice(string Key, RewriteScope Scope, string? ClipId, string Text);

public sealed partial class EditorViewModel
{
    internal const string BringBackClipRewriteLabel = "Bring back Claude's last rewrite (not applied)";

    internal event Action<RewriteSession>? RewriteRestoredByUndo;
    internal bool HasOpenRewrite => openRewrites.Any(session => session.IsOpen);
    internal bool HasPaidRewriteTakes => openRewrites.Any(session => session.IsOpen && session.HoldsPaidWork);
    internal bool HasRewriteWorkInFlight => openRewrites.Any(session => session.IsOpen && session.HasWorkInFlight);
    private readonly Dictionary<string, RewriteSession.Finish> deferredWholeClipFinishes = [];

    internal bool HasDifferentWholeClipFinish(string key, RewriteSession.Finish finish) =>
        deferredWholeClipFinishes.TryGetValue(key, out var current) && !ReferenceEquals(current, finish);

    internal void DeferWholeClipFinish(string key, RewriteSession.Finish finish)
    {
        if (deferredWholeClipFinishes.TryAdd(key, finish)) RewriteFinishDraftChanged();
    }

    internal bool TryReopenDeferredWholeClip(UnappliedRewriteNotice notice) =>
        deferredWholeClipFinishes.TryGetValue(notice.Key, out var finish) && finish.TryReopen(this);

    internal void ForgetDeferredWholeClipFinish(string key, RewriteSession.Finish finish)
    {
        if (!HasDifferentWholeClipFinish(key, finish) && deferredWholeClipFinishes.Remove(key)) RewriteFinishDraftChanged();
    }

    internal void ReleaseFinishedTakeReviews()
    {
        foreach (var entry in undo.Concat(redo)) entry.RewriteFinish?.ReleaseTakes();
    }

    internal void AssociateRestoredRewrite(RewriteSession session, SavedRewriteProposal saved)
    {
        foreach (var entry in redo)
            if (entry.RewriteFinish?.AssociateRestoredReview(session, saved) == true) return;
        foreach (var entry in undo)
            if (entry.RewriteFinish?.AssociateFinishedRemainder(session, saved) == true) return;
    }

    internal bool ApplyRewriteFinish(RewriteSession.Finish? finish, Func<bool> apply)
    {
        undo.TryPeek(out var before);
        if (!apply()) return false;
        if (finish is not null && undo.TryPeek(out var after) && !ReferenceEquals(before, after))
        {
            var entry = after with { RewriteFinish = finish };
            undo.Pop();
            undo.Push(entry);
            if (undoGroup is { } group && ReferenceEquals(group.Top, after)) group.Top = entry;
        }
        return true;
    }

    internal void RevealRewriteFromUndo(RewriteSession session, string scope)
    {
        RewriteRestoredByUndo?.Invoke(session);
        Announce($"Rewrite is back on {scope}. Nothing was sent.");
    }

    internal void RewriteFinishDraftChanged() => OnPropertyChanged(nameof(UnappliedRewrites));

    internal IReadOnlyList<UnappliedRewriteNotice> UnappliedRewrites
    {
        get
        {
            var drafts = cutEdgePaidRoot is { } root ? SavedRewriteProposalStore.UnappliedDrafts(root, Project.Id, DateTimeOffset.UtcNow) : null;
            return (drafts?.Keys ?? []).Union(deferredWholeClipFinishes.Keys, StringComparer.Ordinal)
                .Except(openRewrites.Where(session => session.IsOpen).Select(session =>
                    SavedRewriteProposalStore.ScopeKey(session.IdentityScope, session.IdentityClipId)), StringComparer.Ordinal)
                .Select(key => UnappliedRewrite(key, drafts?.GetValueOrDefault(key))).OfType<UnappliedRewriteNotice>().ToArray();
        }
    }

    internal UnappliedRewriteNotice? UnappliedClipRewrite(string clipId) =>
        UnappliedRewrites.FirstOrDefault(notice => notice.Scope.ClipId == clipId);

    internal string? BringBackRewriteReason(UnappliedRewriteNotice notice) => IsReadOnly ? "This project is read-only."
        : Busy || IsLeaving ? "Wait for the current work to finish."
        : paidRewrites.Count > 0 ? "Close the open Rewrite and keep its takes first."
        : notice.ClipId is { } clipId ? ClipRowRewriteReason(clipId) : RecordingVoiceReason(wholeScope: notice.Scope.First is null);

    internal bool BringBackRewrite(UnappliedRewriteNotice notice)
    {
        if (BringBackRewriteReason(notice) is not null || !UnappliedRewrites.Contains(notice)) return false;
        if (!SetScope(notice.ClipId) && Project.Edits.ActiveClipId != notice.ClipId) return false;
        if (notice.Scope.First is { } first && notice.Scope.Last is { } last) SetSelectionIndices(first, last);
        else ClearSelection();
        return true;
    }

    internal bool DiscardRewrite(UnappliedRewriteNotice notice)
    {
        if (IsReadOnly || Busy || IsLeaving || !UnappliedRewrites.Contains(notice)) return false;
        try
        {
            if (cutEdgePaidRoot is { } root)
            {
                new SavedRewriteProposalStore(root, Project.Id, notice.Scope, notice.ClipId, draft: true).Remove();
                new SavedRewriteProposalStore(root, Project.Id, notice.Scope, notice.ClipId).DiscardWording(DateTimeOffset.UtcNow);
            }
            deferredWholeClipFinishes.Remove(notice.Key);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Notice = "Couldn't discard the saved rewrite.";
            Announce(Notice);
            return false;
        }
        savedPaidScopesMemo = null;
        CutEdgeInputsChanged();
        OnPropertyChanged(nameof(UnappliedRewrites));
        return true;
    }

    private UnappliedRewriteNotice? UnappliedRewrite(string key, int? remainingPhrases)
    {
        const string clipPrefix = "clip:";
        const string selectionPrefix = "selection:";
        if (key == "full") return new(key, RewriteScope.FullTake, null, Text("the full take"));
        if (key.StartsWith(clipPrefix, StringComparison.Ordinal))
        {
            var clipId = key[clipPrefix.Length..];
            return Clips.FirstOrDefault(clip => clip.Id == clipId) is { } clip
                ? new(key, RewriteScope.Clip(clipId), clipId, Text($"clip {clip.Number}")) : null;
        }
        if (!key.StartsWith(selectionPrefix, StringComparison.Ordinal)) return null;
        var selection = key[selectionPrefix.Length..].Split(':', 2);
        var bounds = selection[0].Split('-', 2);
        if (selection.Length != 2 || bounds.Length != 2 || !int.TryParse(bounds[0], NumberStyles.None, CultureInfo.InvariantCulture, out var first) ||
            !int.TryParse(bounds[1], NumberStyles.None, CultureInfo.InvariantCulture, out var last) || last < first || last >= Words.Count) return null;
        var enclosingClip = selection[1].Length > 0 ? selection[1] : null;
        if (enclosingClip is not null && !Clips.Any(clip => clip.Id == enclosingClip)) return null;
        return new(key, RewriteScope.Selection(first, last), enclosingClip, Text("these words"));

        string Text(string scope) => remainingPhrases switch
        {
            1 => $"1 phrase of Claude's rewrite of {scope} wasn't applied.",
            > 1 => $"{remainingPhrases} phrases of Claude's rewrite of {scope} weren't applied.",
            _ => $"Claude's rewrite of {scope} wasn't applied."
        };
    }
}
