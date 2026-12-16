using VoxClip.App.Services;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;

namespace VoxClip.App.ViewModels;

public sealed partial class EditorViewModel
{
    private bool awaitsImportedRetakes;
    private (int CommandCount, HashSet<string> CutWordIds)? spokenRetakeReview;

    public string? SpokenRetakeReviewTitle => spokenRetakeReview?.CommandCount switch
    {
        null => null,
        1 => "Cut 1 spoken “cut this” retake",
        var count => $"Cut {count} spoken “cut this” retakes"
    };

    public string? SpokenRetakeUndoReason => spokenRetakeReview is not { } review ? null
        : IsReadOnly || IsLeaving || state is null ? "The transcript isn’t editable right now."
        : !review.CutWordIds.Overlaps(state.CutWordIds) ? "These cuts have already been undone."
        : null;

    public bool CanUndoSpokenRetakes => spokenRetakeReview is not null && SpokenRetakeUndoReason is null;
    public bool ShowsSpokenRetakeReview => spokenRetakeReview is not null;
    public bool ShowsSpokenRetakeUndoReason => SpokenRetakeUndoReason is not null;

    private bool ApplyImportedSpokenRetakes()
    {
        if (!awaitsImportedRetakes || project.Transcript is not { } transcript || state is null) return false;
        awaitsImportedRetakes = false;
        if (IsReadOnly || IsLeaving) return false;
        var proposal = SpokenEditCommands.Propose(transcript.Words, state.CutWordIds);
        if (proposal.CutWordIds.Count == 0) return false;
        var cutIds = transcript.Words.Select(word => word.Id).Where(proposal.CutWordIds.Contains).ToArray();
        if (!ApplyBatch([new EditOperation.SetWordCuts(cutIds, true)], "Cut spoken retakes")) return false;
        if (!ClaudeModeOn)
        {
            SetSpokenRetakeReview(proposal);
            Refresh();
        }
        return true;
    }

    internal void RestoreFolderImportRetakeReview(SpokenEditCommands.Proposal? proposal)
    {
        if (IsReadOnly || IsLeaving || undo.Count > 0 || redo.Count > 0 || state is null || proposal is null ||
            !proposal.CutWordIds.IsSubsetOf(state.CutWordIds)) return;
        var beforeIds = project.Edits.CutWordIds.Where(id => !proposal.CutWordIds.Contains(id)).ToArray();
        var beforeProject = project with { Edits = project.Edits with { CutWordIds = beforeIds } };
        var beforeState = state with { CutWordIds = beforeIds.ToHashSet(StringComparer.Ordinal) };
        undo.Push(new(beforeState, beforeProject, true, "Cut spoken retakes"));
        OnPropertyChanged(nameof(CanUndo));
        OnPropertyChanged(nameof(UndoActionName));
        if (ClaudeModeOn) KeepSpokenRetakes();
    }

    private ProjectEdits EditsForStoryTranscript(Transcript transcript)
    {
        var edits = project.Edits;
        if (!awaitsImportedRetakes || HasTranscript) return edits;
        var cuts = edits.CutWordIds.ToHashSet(StringComparer.Ordinal);
        cuts.UnionWith(SpokenEditCommands.Propose(transcript.Words, cuts).CutWordIds);
        return edits with { CutWordIds = cuts.Order(StringComparer.Ordinal).ToArray() };
    }

    internal void KeepSpokenRetakes()
    {
        if (spokenRetakeReview is null || IsReadOnly || IsLeaving) return;
        SetSpokenRetakeReview(null);
        Refresh();
    }

    internal void KeepSpokenRetakesInClaudeMode()
    {
        if (ClaudeModeOn) KeepSpokenRetakes();
    }

    internal void UndoSpokenRetakes()
    {
        if (spokenRetakeReview is { } review && CanUndoSpokenRetakes &&
            ApplyBatch([new EditOperation.SetWordCuts(review.CutWordIds.ToArray(), false)], "Undo spoken retake cuts")) KeepSpokenRetakes();
    }

    private void SetSpokenRetakeReview(SpokenEditCommands.Proposal? proposal)
    {
        if (spokenRetakeReview is null && proposal is null) return;
        spokenRetakeReview = proposal is null ? null : (proposal.CommandCount, proposal.CutWordIds.ToHashSet(StringComparer.Ordinal));
        OnPropertyChanged(nameof(SpokenRetakeReviewTitle));
        OnPropertyChanged(nameof(ShowsSpokenRetakeReview));
        NotifySpokenRetakeUndo();
    }

    private void NotifySpokenRetakeUndo()
    {
        OnPropertyChanged(nameof(SpokenRetakeUndoReason));
        OnPropertyChanged(nameof(CanUndoSpokenRetakes));
        OnPropertyChanged(nameof(ShowsSpokenRetakeUndoReason));
    }
}
