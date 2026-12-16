using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.App.ViewModels;

/// <summary>Pure Voice Lab placement (#129): local edits, accept, and cut-edge seating on a basis project. The editor commits the result.</summary>
internal static class VoiceLabPlacement
{
    internal sealed record Result(Project Present, EditState State);

    internal static Project Apply(Project basis, IReadOnlyList<VoiceLabSegment> segments, IReadOnlyList<VoiceLabAsset> assets,
        VoiceLabVoiceReference? voice, VoiceLabOutputScope scope, string actionName, DateTimeOffset modifiedAt,
        IReadOnlyList<EditOperation>? localOperations = null,
        IReadOnlyDictionary<string, IReadOnlyList<VoiceLabRateSample>>? speakingRateSamples = null)
    {
        var state = EditingEngine.FromProject(basis) ?? throw new VoiceLabProjectException(VoiceLabProjectErrorCode.InvalidScope);
        var when = modifiedAt <= basis.ModifiedAt ? basis.ModifiedAt.AddTicks(1) : modifiedAt;
        return Place(basis, state, new VoiceLabEditCommand.AcceptAll(segments, assets, voice), scope, actionName, when, true,
            localOperations, speakingRateSamples, EditingEngine.Reduce, Seat)?.Present
            ?? throw new VoiceLabProjectException(VoiceLabProjectErrorCode.InvalidSegment);
    }

    internal static Result? Place(Project basis, EditState state, VoiceLabEditCommand command, VoiceLabOutputScope scope,
        string? actionName, DateTimeOffset modifiedAt, bool isDirty, IReadOnlyList<EditOperation>? localOperations,
        IReadOnlyDictionary<string, IReadOnlyList<VoiceLabRateSample>>? speakingRateSamples,
        Func<EditState, EditOperation, EditState> reduce, Func<Project, Project, Project> seatCuts)
    {
        var nextState = state;
        foreach (var operation in localOperations ?? []) nextState = reduce(nextState, operation);
        var combined = nextState == state ? basis : EditingEngine.ApplyToProject(basis, nextState);
        if (speakingRateSamples is not null && command is VoiceLabEditCommand.AcceptAll)
            combined = combined with { VoiceLab = combined.VoiceLab with { SpeakingRateSamples = speakingRateSamples } };
        var history = new VoiceLabEditHistory(combined, isDirty);
        var change = command is VoiceLabEditCommand.AcceptAll all
            ? history.Apply(all.Segments, all.Assets, all.Voice, scope, actionName!, modifiedAt)
            : history.Apply(command, modifiedAt, scope);
        if (ReferenceEquals(change.Present, combined) && nextState == state) return null;
        var present = seatCuts(basis, change.Present);
        var seated = ReferenceEquals(present, change.Present) ? nextState
            : nextState with { CutEdges = present.Edits.CutEdges ?? System.Collections.ObjectModel.ReadOnlyDictionary<string, double>.Empty };
        return new(present, seated);
    }

    internal static Project Seat(Project before, Project after)
    {
        var cutsChanged = !new HashSet<string>(before.Edits.CutWordIds, StringComparer.Ordinal).SetEquals(after.Edits.CutWordIds);
        if (!cutsChanged && after.Edits.CutEdges is not { Count: > 0 } && before.Edits.CutEdges is not { Count: > 0 }) return after;
        try { return CutEdges.Finalize(before, after, new Dictionary<string, AudioEnvelope>()); }
        catch (Exception exception) when (exception is not OutOfMemoryException) { return after; }
    }
}
