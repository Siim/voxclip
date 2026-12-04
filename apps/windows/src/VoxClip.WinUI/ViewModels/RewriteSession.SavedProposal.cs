using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed partial class RewriteSession
{
    private SavedRewriteProposalStore? proposalStore;
    private SavedRewriteProposalStore? draftStore;
    private string? savedProposalRoot;
    private SavedRewriteProposal? setAsideDraft;
    private Guid? draftId;
    private bool editedProposal;
    private SavedRewriteProposal? restoredProposal;
    private Func<RewriteSession, bool>? matchesRestoredPaidDraft;
    private string? proposalInputs;
    private string? answeredInstruction;
    private bool ownsSavedProposal;
    private bool suppressProposalWrite;
    private int recoverableTakes;
    private string? paidVoice;
    private readonly Dictionary<Guid, decimal> journaledTakes = [];

    internal string? RestoredVoice => RestoredTakesPending > 0 ? restoredProposal?.VoiceRecordId : null;
    internal bool HasRestoredProposal => restoredProposal is not null || restoredDraft;
    private bool restoredDraft;
    private int? partialUseRemainingPhrases;
    private bool HasSessionTakes => generationWindows.Any(window => window.HasPaidTakes);

    private sealed record TextFixApplication(Project BeforeProject, SavedRewriteProposal Before, SavedRewriteProposal After,
        int Count, int Revision, bool Applied, Finish? Finish, Func<RewriteSession, bool> MatchesReview);
    private TextFixApplication? textFixApplication;
    private bool applyingMixedTextFixes;

    private TextFixApplication? CurrentTextFixApplication => textFixApplication is { } application && application.Revision == ProposalRevision
        ? application : null;

    internal string? TextFixesHeadline
    {
        get
        {
            if (!wordingInputsCurrent || CurrentTextFixApplication is not { Applied: true } application ||
                PendingNewWords is not { Length: > 0 } phrases) return null;
            var count = application.Count == 1 ? "1 text fix" : $"{application.Count} text fixes";
            var left = phrases.Length == 1 ? "1 phrase left: it needs" : $"{phrases.Length} phrases left: they need";
            var need = AllPendingVoiceTimingStep is null ? "your voice" : "wording that fits";
            return $"{count} applied. {left} {need}.";
        }
    }

    internal bool CanUndoTextFixes => IsOpen && wordingInputsCurrent && !HoldsPaidWork && !Editor.Busy && !Editor.IsReadOnly && !Editor.IsLeaving
        && CurrentTextFixApplication is { Applied: true } application && Editor.CanUndoTo(application.BeforeProject);

    internal void UndoTextFixes()
    {
        if (CanUndoTextFixes) Editor.Undo();
    }

    private bool ApplyMixedTextFixes(RewriteReview review, SavedRewritePhraseWording[] typedWording, bool announce = true)
    {
        var beforeProject = Project;
        var finish = CaptureFinish(isFinished: false);
        var count = TextFixCount;
        var id = draftId ?? Guid.NewGuid();
        var before = new SavedRewriteProposal(DraftInputs(beforeProject), answeredInstruction ?? Instruction, SavedChanges(review),
            fitKept.Order().ToArray(), priceOverrides.Order().ToArray(), null, 0, 0, [], NewWords)
            { DraftId = id, Edited = editedProposal ? true : null, OwnWordsByPhrase = typedWording, PhraseThreads = SaveThreadHistory() };
        var remaining = RemainingVoiceChanges(review);
        applyingMixedTextFixes = true;
        try
        {
            if (!Editor.ApplyRewriteFinish(finish, () => Editor.ApplyBatch(LocalOperations()))) return false;
            if (RebaseRemainingVoiceDraft(Editor.Project, remaining, typedWording, id) is not { } after || !RestoreMixedDraft(Editor.Project, after))
            {
                Editor.Undo();
                RestoreMixedDraft(Editor.Project, before);
                Changed?.Invoke(this, EventArgs.Empty);
                return false;
            }
            textFixApplication = new(beforeProject, before, after, count, ProposalRevision, Applied: true, finish, CaptureReviewMatch());
            Changed?.Invoke(this, EventArgs.Empty);
            if (announce && TextFixesHeadline is { } headline) Editor.Announce(headline);
            return true;
        }
        finally { applyingMixedTextFixes = false; }
    }

    private bool FollowMixedTextFixHistory(Project next)
    {
        if (CurrentTextFixApplication is not { } application) return false;
        var target = application.Applied ? application.Before : application.After;
        if (target.Inputs != DraftInputs(next)) return false;
        if (!application.MatchesReview(this))
        {
            if (application.Applied || takePlanReview is not { } review || target.DraftId is not { } id ||
                RebaseRemainingVoiceDraft(next, RemainingVoiceChanges(review, includeExcluded: true), DraftOwnWords(), id) is not { } rebased)
                return false;
            application = application with { Before = CaptureReview(review), After = rebased };
            target = rebased;
        }
        if (!RestoreMixedDraft(next, target)) return false;
        textFixApplication = application with { Applied = !application.Applied, Revision = ProposalRevision, MatchesReview = CaptureReviewMatch() };
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    private bool RestoreMixedDraft(Project next, SavedRewriteProposal draft)
    {
        changeStates.Clear(); fitKept.Clear(); priceOverrides.Clear(); ownWords.Clear(); wordings.Clear();
        ResetScopeInputs(next);
        wordingInputsCurrent = true;
        return RestoreProposal(draft, fromDisk: false);
    }
    private int RestoredTakesPending => HasSessionTakes ? 0 : recoverableTakes;
    internal bool CanDiscardPaidProposal => !IsGeneratingBatch && !applyingBatch && AutoFix.Work is null &&
        generationWindows.All(window => !window.IsRunning && !window.IsPreparing);
    internal string? SavedProposalNote => restoredProposal is null ? null : RestoredTakesPending switch
    {
        0 when !HasSessionTakes && restoredProposal.PatchTakes > 0 => "Your Rewrite from before VoxClip closed is back, but its paid takes can't be put back.",
        0 => null,
        _ when RestoredVoice is { } voice && generationWindows.Any(window => window.VoiceId is { } chosen && chosen != voice) =>
            "Your paid takes are kept, but they were made with a different voice. Choose that voice to use them again.",
        1 when restoredProposal.PatchTakes == 1 => "Your paid take from before VoxClip closed is kept: Make Takes uses it again and pays only for the word checks.",
        var count when count == restoredProposal.PatchTakes => $"Your {count} paid takes from before VoxClip closed are kept: Make Takes uses them again and pays only for the word checks.",
        1 => $"1 of your {restoredProposal.PatchTakes} paid takes from before VoxClip closed is kept. Make Takes uses it again and prices new voice for the rest.",
        var count => $"{count} of your {restoredProposal.PatchTakes} paid takes from before VoxClip closed are kept. Make Takes uses them again and prices new voice for the rest.",
    };
    internal string? WaitingInstructionNote => restoredProposal is { } restored && !string.IsNullOrWhiteSpace(Instruction) &&
        Instruction != restored.Instruction && Instruction != "Fix mistakes"
            ? $"“{Instruction}” waits: Rewrite Again asks it, and asks first before your paid work goes." : null;

    internal bool ConfigureSavedProposal(string paidRoot, bool restore = true)
    {
        if (proposalStore is not null) return false;
        savedProposalRoot = paidRoot;
        proposalStore = new(paidRoot, Project.Id, identityScope, identityClipId);
        draftStore = new(paidRoot, Project.Id, identityScope, identityClipId, draft: true);
        Changed += SaveOnChanged;
        if (!restore || ProposalRevision != 0) return false;
        var now = DateTimeOffset.UtcNow;
        if (proposalStore.Load(Project, now) is { Changes.Count: > 0 } paid && RestoreProposal(paid))
        {
            Editor.AssociateRestoredRewrite(this, paid);
            return true;
        }
        if (draftStore.Load(Project, now, includeSetAside: true) is not { } saved) return false;
        if (saved.Inputs == draftStore.Inputs(Project))
        {
            if (!RestoreProposal(saved)) return false;
            if (saved.PatchTakes > 0) matchesRestoredPaidDraft = CaptureReviewMatch();
            Editor.AssociateRestoredRewrite(this, saved);
            return true;
        }
        setAsideDraft = saved;
        wordingInputsCurrent = false;
        return true;
    }

    private void ReadRecoverableTakes(SavedRewriteProposal saved)
    {
        recoverableTakes = 0;
        if (saved.PatchTakes == 0 || savedProposalRoot is not { } root) return;
        var requests = VoiceLabTakeJournalSettlement.RecoverableRequests(Project.Id, root, DateTimeOffset.UtcNow);
        recoverableTakes = Math.Min(saved.PatchTakes, saved.PatchRequests.Distinct().Count(requests.Contains));
    }

    private bool RestoreProposal(SavedRewriteProposal saved, bool fromDisk = true)
    {
        var tokens = Source.Where(word => word.Kind == Core.Domain.Shared.WordKind.Word)
            .Sum(word => EditingAlgorithms.SplitWords(word.Text).Count);
        var limit = 0;
        foreach (var change in saved.Changes)
        {
            var hunk = change.Hunk;
            if (hunk.SourceStartIndex < limit || hunk.SourceEndIndex < hunk.SourceStartIndex || hunk.SourceEndIndex > tokens) return false;
            if (hunk.Kind == VoiceLabDiffHunkKind.TextOnly && hunk.SourceWordIds.Count != hunk.CorrectedTexts.Count) return false;
            limit = hunk.SourceEndIndex;
        }
        var originalWords = NewWords;
        automaticallyUnavailable.Clear();
        scopeHunks = saved.Changes.Select(change => new ScopeRewriteDiff.Hunk(change.Hunk, change.InsertionAfterItemId,
            change.Lines, change.Reasons, change.CheckThis)).ToArray();
        foreach (var (change, index) in saved.Changes.Select((change, index) => (change, index)))
            changeStates[index + 1] = change.State switch { "kept" => TranscriptChangeState.Kept, "excluded" => TranscriptChangeState.Excluded, _ => TranscriptChangeState.Pending };
        fitKept.UnionWith(saved.Kept);
        priceOverrides.UnionWith(saved.PricedAnyway);
        if (saved.OwnWords is not null)
            foreach (var (index, text) in saved.OwnWords.Where(pair => pair.Key >= 0 && pair.Value is not null))
            {
                ownWords[index] = text;
                wordings[index] = PhraseWording.OwnWords;
            }
        NewWords = saved.NewWords ?? originalWords;
        RefreshReview();
        if (Review is null)
        {
            scopeHunks = null;
            changeStates.Clear(); fitKept.Clear(); priceOverrides.Clear(); ownWords.Clear(); wordings.Clear();
            NewWords = originalWords;
            RefreshReview();
            return false;
        }
        if (saved.OwnWordsByPhrase is { Count: > 0 } typedByPhrase)
        {
            foreach (var (phrase, index) in PricedVoiceHunks.Select((phrase, index) => (phrase, index)))
            {
                var typed = typedByPhrase.FirstOrDefault(item => item is { Ordinals: not null, Text: not null } &&
                    item.Ordinals.SequenceEqual(phrase.Ordinals));
                if (typed is null) continue;
                ownWords[index] = typed.Text;
                wordings[index] = PhraseWording.OwnWords;
            }
        }
        Instruction = answeredInstruction = saved.Instruction;
        WordingFitCompleted = true;
        proposalInputs = saved.Inputs;
        draftId = saved.DraftId;
        partialUseRemainingPhrases = saved.PartialUseRemainingPhrases;
        editedProposal = saved.Edited == true || ownWords.Count > 0;
        RestoreThreadHistory(saved.PhraseThreads);
        if (saved.PatchTakes > 0) { restoredProposal = saved; ownsSavedProposal = true; }
        else if (fromDisk) restoredDraft = true;
        if (fromDisk) ReadRecoverableTakes(saved);
        ProposalRevision++;
        return true;
    }

    internal void PaidTakeSaved(Guid request, string voice, decimal? usd)
    {
        if (!IsOpen || proposalStore is null) return;
        suppressProposalWrite = false;
        paidVoice = voice;
        journaledTakes.TryAdd(request, usd ?? 0);
        PersistSavedProposal();
    }

    private void SaveOnChanged(object? sender, EventArgs args) => PersistSavedProposal();

    private void PersistSavedProposal()
    {
        if (!IsOpen || suppressProposalWrite || proposalStore is not { } store || takePlanReview is not { Diff.Hunks.Count: > 0 } review) return;
        if (matchesRestoredPaidDraft?.Invoke(this) == true && !HasSessionTakes && journaledTakes.Count == 0) return;
        var saved = CaptureReview(review);
        var paid = saved.PatchTakes > 0;
        if (!paid && (ProposalRevision == 0 || draftStore is null)) return;
        try
        {
            (paid ? store : draftStore!).Save(saved, DateTimeOffset.UtcNow);
            matchesRestoredPaidDraft = null;
            if (paid) ownsSavedProposal = true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or VoiceConsentException or VoiceLabException)
        { UiError.WriteFailure(error, "Rewrite proposal save"); }
    }

    private SavedRewriteProposal CaptureReview(RewriteReview review)
    {
        var paidRows = generationWindows.SelectMany(window => window.Rows).Where(row => row.AcceptedRequestIds.Count > 0).ToArray();
        var paid = restoredProposal is not null || paidRows.Length > 0 || journaledTakes.Count > 0;
        if (ProposalRevision != 0) draftId ??= Guid.NewGuid();
        var changes = SavedChanges(review, retryUnavailable: !paid);
        var requests = journaledTakes.Keys.Concat(restoredProposal?.PatchRequests ?? [])
            .Concat(paidRows.Select(row => row.Receipt?.ActionId).OfType<Guid>()).Distinct().Order().ToArray();
        var restoredRequests = restoredProposal?.PatchRequests.ToHashSet() ?? [];
        var rowsUsd = paidRows.Sum(row => row.Quote?.PricedActions.Where(action => row.AcceptedRequestIds.Contains(action.Id) &&
            !restoredRequests.Contains(action.Id) && !journaledTakes.ContainsKey(action.Id)).Sum(action => action.Estimate.Usd ?? 0) ?? 0);
        return new(proposalInputs ??= DraftInputs(Project), answeredInstruction ?? Instruction, changes, fitKept.Order().ToArray(),
            priceOverrides.Order().ToArray(), paid ? paidVoice ?? restoredProposal?.VoiceRecordId ?? Generation?.VoiceId : null,
            Math.Max(requests.Length, Math.Max(restoredProposal?.PatchTakes ?? 0, paidRows.Length)),
            (restoredProposal?.PatchUsd ?? 0) + journaledTakes.Values.Sum() + rowsUsd, requests, reviewedWords, SavedOwnWords())
            { DraftId = draftId, Edited = editedProposal ? true : null, PhraseThreads = SaveThreadHistory(),
                PartialUseRemainingPhrases = partialUseRemainingPhrases };
    }

    private string DraftInputs(Project project) => draftStore?.Inputs(project) ??
        ProjectVoiceTakeIdentity.RewriteInputsKey(project, identityScope, identityClipId);

    private IReadOnlyDictionary<int, string>? SavedOwnWords()
    {
        var typed = ownWords.Where(pair => Wording(pair.Key) == PhraseWording.OwnWords).OrderBy(pair => pair.Key)
            .ToDictionary(pair => pair.Key, pair => pair.Value);
        return typed.Count == 0 ? null : typed;
    }

    private SavedRewritePhraseWording[] DraftOwnWords()
    {
        if (SavedOwnWords() is not { } typed) return [];
        var phrases = PricedVoiceHunks;
        return typed.Where(pair => pair.Key < phrases.Count)
            .Select(pair => new SavedRewritePhraseWording(phrases[pair.Key].Ordinals, pair.Value)).ToArray();
    }

    private SavedRewriteChange[] SavedChanges(RewriteReview review, bool retryUnavailable = false) => review.Diff.Hunks.Select((hunk, index) =>
    {
        var meta = scopeHunks?.ElementAtOrDefault(index);
        var state = changeStates.GetValueOrDefault(index + 1) switch
        {
            TranscriptChangeState.Kept => "kept",
            TranscriptChangeState.Excluded when !retryUnavailable || !automaticallyUnavailable.Contains(UnavailableKey(hunk)) => "excluded",
            _ => "pending"
        };
        return new SavedRewriteChange(hunk, meta?.InsertionAfterItemId, meta?.CheckThis ?? false, meta?.Lines ?? [], meta?.Reasons ?? [], state);
    }).ToArray();

    private SavedRewriteProposal? FinishApplyingDraft(SavedRewritePhraseWording[] typedWording,
        IReadOnlySet<int>? finishedVoiceOrdinals = null, IReadOnlyList<RewriteGeneration>? unusedWindows = null)
    {
        suppressProposalWrite = true;
        if (draftStore is null || ProposalRevision == 0 || takePlanReview is not { } review) return null;
        var remaining = RemainingVoiceChanges(review, finishedVoiceOrdinals);
        if (remaining.Length == 0) { ForgetDraft(); return null; }
        if (RebaseRemainingVoiceDraft(Editor.Project, remaining, typedWording, Guid.NewGuid()) is not { } draft) return null;
        if (unusedWindows is not null)
        {
            var ordinals = remaining.Select(item => item.Ordinal).ToHashSet();
            var phrases = 0;
            foreach (var hunk in generatedVoiceHunks)
            {
                if (!ordinals.Overlaps(hunk.Ordinals)) continue;
                phrases++;
                ordinals.ExceptWith(hunk.Ordinals);
            }
            draft = draft with { PartialUseRemainingPhrases = phrases + ordinals.Count };
        }
        var unusedRows = unusedWindows?.SelectMany(window => window.Rows).Where(row => row.Receipt is not null).ToArray() ?? [];
        if (unusedRows.Length > 0)
        {
            var requests = unusedRows.Select(row => row.Receipt!.ActionId).Distinct().Order().ToArray();
            var cost = unusedRows.SelectMany(row => row.Quote?.PricedActions.Where(action => row.AcceptedRequestIds.Contains(action.Id)) ?? [])
                .DistinctBy(action => action.Id).Sum(action => action.Estimate.Usd ?? 0);
            draft = draft with { VoiceRecordId = unusedWindows!.Select(window => window.VoiceId).FirstOrDefault(voice => voice is not null),
                PatchTakes = requests.Length, PatchUsd = cost, PatchRequests = requests };
        }
        return SaveRebasedDraft(draft);
    }

    private SavedRewriteProposal? SaveRebasedDraft(SavedRewriteProposal draft)
    {
        if (draftStore is not { } store) return null;
        try
        {
            var now = DateTimeOffset.UtcNow;
            store.Save(draft, now);
            return store.Load(Editor.Project, now);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or VoiceConsentException or VoiceLabException)
        { UiError.WriteFailure(error, "Rewrite draft rebase"); }
        return null;
    }

    private (SavedRewriteChange Change, int Ordinal)[] RemainingVoiceChanges(RewriteReview review, IReadOnlySet<int>? finishedVoiceOrdinals = null,
        bool includeExcluded = false) =>
        SavedChanges(review).Select((change, index) => (Change: change, Ordinal: index + 1))
            .Where(item => item.Change.Hunk.Kind == VoiceLabDiffHunkKind.Voice && (includeExcluded || item.Change.State != "excluded") &&
                finishedVoiceOrdinals?.Contains(item.Ordinal) != true).ToArray();

    private SavedRewriteProposal? RebaseRemainingVoiceDraft(Project next, (SavedRewriteChange Change, int Ordinal)[] remaining,
        SavedRewritePhraseWording[] typedWording, Guid id, SavedRewriteProposal? origin = null)
    {
        try
        {
            var source = requestedScope is { } scope
                ? ScopeRewritePlan.Make(next, scope, "Fix mistakes", next.Transcript?.Language ?? "en", Envelope).Lines.SelectMany(line => line.Items)
                : Editor.Words.Skip(identityScope.First!.Value).Take(identityScope.Last!.Value - identityScope.First.Value + 1)
                    .Select(word => word with { Text = Editor.DisplayText(word) });
            var before = DraftTokens(Source).ToArray();
            var after = DraftTokens(source).ToArray();
            var positions = after.Select((token, index) => (Key: (token.Id, token.Offset), Index: index))
                .ToDictionary(item => item.Key, item => item.Index);
            var changes = new List<SavedRewriteChange>();
            var wording = new List<string>();
            var cursor = 0;
            foreach (var (change, _) in remaining)
            {
                var hunk = change.Hunk;
                var start = hunk.SourceStartIndex;
                var end = hunk.SourceEndIndex;
                if (start == end)
                {
                    while (start < before.Length && !positions.ContainsKey((before[start].Id, before[start].Offset))) start++;
                    start = end = start == before.Length ? after.Length : positions[(before[start].Id, before[start].Offset)];
                }
                else
                {
                    if (!positions.TryGetValue((before[start].Id, before[start].Offset), out var first) ||
                        !positions.TryGetValue((before[end - 1].Id, before[end - 1].Offset), out var last)) return null;
                    start = first;
                    end = last + 1;
                }
                if (start < cursor || end < start) return null;
                wording.AddRange(after.Skip(cursor).Take(start - cursor).Select(token => token.Text));
                wording.AddRange(hunk.NewTokens);
                changes.Add(change with { Hunk = hunk with { SourceStartIndex = start, SourceEndIndex = end } });
                cursor = end;
            }
            wording.AddRange(after.Skip(cursor).Select(token => token.Text));
            var ordinals = remaining.Select((item, index) => (item.Ordinal, New: index + 1)).ToDictionary(item => item.Ordinal, item => item.New);
            var kept = fitKept.Where(ordinals.ContainsKey).Select(ordinal => ordinals[ordinal]).Order().ToArray();
            var priced = priceOverrides.Where(ordinals.ContainsKey).Select(ordinal => ordinals[ordinal]).Order().ToArray();
            var oldHunks = origin?.Changes.Select(change => change.Hunk) ?? takePlanReview?.Diff.Hunks ?? [];
            var appliedCorrections = oldHunks.Select((hunk, index) => (hunk, Ordinal: index + 1))
                .Where(item => item.hunk.Kind == VoiceLabDiffHunkKind.TextOnly && item.hunk.SourceWordIds.Zip(item.hunk.CorrectedTexts)
                    .All(pair => next.Edits.Corrections.GetValueOrDefault(pair.First) == pair.Second))
                .Select(item => item.Ordinal).ToHashSet();
            var typed = typedWording.Where(phrase => phrase.Ordinals.Any(ordinals.ContainsKey) &&
                    phrase.Ordinals.All(ordinal => ordinals.ContainsKey(ordinal) || appliedCorrections.Contains(ordinal)))
                .Select(phrase => phrase with { Ordinals = phrase.Ordinals.Where(ordinals.ContainsKey).Select(ordinal => ordinals[ordinal]).ToArray() }).ToArray();
            var replies = (origin is null ? SaveThreadHistory() : origin.PhraseThreads)?.Where(phrase => ordinals.ContainsKey(phrase.Ordinal)).Select(phrase =>
            {
                var ordinal = ordinals[phrase.Ordinal];
                return phrase with { Ordinal = ordinal, SourceSpan = Span(changes[ordinal - 1].Hunk) };
            }).ToArray();
            return new(DraftInputs(next), origin?.Instruction ?? answeredInstruction ?? Instruction, changes, kept, priced, null, 0, 0, [], string.Join(" ", wording))
                { DraftId = id, Edited = origin is null ? editedProposal ? true : null : origin.Edited, OwnWordsByPhrase = typed.Length > 0 ? typed : null,
                    PhraseThreads = replies, PartialUseRemainingPhrases = origin is null ? partialUseRemainingPhrases : origin.PartialUseRemainingPhrases };
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or VoiceConsentException or VoiceLabException or ScopeRewritePlanException)
        { UiError.WriteFailure(error, "Rewrite draft rebase"); return null; }
    }

    private static IEnumerable<(string Id, int Offset, string Text)> DraftTokens(IEnumerable<TimedWord> words) => words
        .Where(word => word.Kind == WordKind.Word)
        .SelectMany(word => EditingAlgorithms.SplitWords(word.Text).Select((token, index) => (word.Id, index, token)));

    private void ForgetDraft(Guid? originId = null)
    {
        var id = originId ?? setAsideDraft?.DraftId ?? draftId;
        try
        {
            if (id is not null && draftStore?.Load(Project, DateTimeOffset.UtcNow, includeSetAside: true)?.DraftId == id)
                draftStore.Remove();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { UiError.WriteFailure(error, "Rewrite draft discard"); }
        draftId = null;
        restoredDraft = false;
        partialUseRemainingPhrases = null;
        setAsideDraft = null;
    }

    internal void ForgetSavedProposal(bool forgetDraft = true)
    {
        if (ownsSavedProposal)
        {
            if (forgetDraft) ForgetDraft();
            try { proposalStore?.Remove(); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            { UiError.WriteFailure(error, "Rewrite proposal discard"); }
        }
        ownsSavedProposal = false;
        suppressProposalWrite = true;
        restoredProposal = null;
        proposalInputs = null;
        recoverableTakes = 0;
        paidVoice = null;
        journaledTakes.Clear();
    }

    internal bool DiscardForAnotherProposal()
    {
        if (!IsOpen || !CanDiscardPaidProposal) return false;
        RetireGenerationWindows();
        ForgetSavedProposal();
        ReconcileGenerationWindows();
        KeepWorking();
        return true;
    }
}
