using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed record RewritePaidReviewChange(string Identity, Func<Task<bool>> Apply, bool Shorter);

/// <summary>The review's inline discard row (design.md §6.3 "Paid takes"): its question, its buttons and the row's Narrator name. A thread
/// version that waits names what goes, the change's paid takes, with the Mac's copy in sentence case; every other review change keeps
/// "Discard paid takes to change this review?" with Cancel.</summary>
internal sealed record RewritePaidReviewQuestion(string Question, string Cancel, string Confirm, string Name)
{
    internal const string Detail = "Your paid takes are kept until you confirm. Changing the reviewed words or included phrases discards these takes and needs a new price.";
    internal static readonly RewritePaidReviewQuestion Review = new("Discard paid takes to change this review?", "Cancel", "Discard takes and continue",
        "Discard paid takes confirmation");
    /// <summary>For a version of change <paramref name="ordinal"/> that replaces <paramref name="takes"/> paid takes (0: still being made).</summary>
    internal static RewritePaidReviewQuestion ThreadVersion(int takes, int ordinal)
    {
        var question = RewriteThreadDisplay.DiscardTakesQuestion(takes, ordinal);
        return new(question, "Keep working", "Discard takes and continue", question);
    }
}

internal sealed partial class RewriteSession
{
    internal bool HasPaidTakes => RestoredTakesPending > 0 || HasSessionTakes;
    internal bool HoldsPaidWork => HasPaidTakes || HoldsWholeClipWork;
    internal bool HasWorkInFlight => IsProposing || WordingFitRunning || Reasking is not null || Thread.Sending is not null || WholeClipBusy ||
        IsGeneratingBatch || AutoFix.Work is not null || generationWindows.Any(window => window.IsRunning || window.IsPreparing);
    /// <summary>The paid takes a change of the review discards; 0 while the first ones are still being made.</summary>
    internal int PaidTakeCount => Math.Max(RestoredTakesPending, generationWindows.Sum(window => window.PaidTakeCount));
    /// <summary>Closing Rewrite (the panel's X, Esc) asked first because it holds paid takes (Mac <c>confirmDiscardPaidWork(.close)</c>,
    /// design.md R2 "Closing Rewrite"): the question shows inline with Keep Working, the default, and Discard and Close.</summary>
    internal bool CloseAsked { get; private set; }
    /// <summary>"Close Rewrite and discard 3 paid takes?", or "the takes being made" while the first are still being made. Another
    /// Rewrite opening in this one's place (<paramref name="newRewrite"/>, Mac <c>.newRewrite</c>) asks "Start a new Rewrite and discard
    /// 3 paid takes?".</summary>
    internal static string CloseQuestion(int takes, bool newRewrite = false)
    {
        var lead = newRewrite ? "Start a new Rewrite" : "Close Rewrite";
        return takes switch
        {
            0 => lead + " and discard the takes being made?",
            1 => lead + " and discard 1 paid take?",
            _ => $"{lead} and discard {takes} paid takes?",
        };
    }
    /// <summary>Another Rewrite was asked for over paid takes while this one's panel can't come forward to ask: nothing opens, and the
    /// editor's notice names the step that shows Rewrite again. A job that stays holds the column (<paramref name="job"/>, its label):
    /// "Finish or close Export to see Rewrite, then use or discard its paid takes before starting another. They are kept."</summary>
    internal static string ReplaceHeldNotice(string? job) => string.IsNullOrWhiteSpace(job)
        ? "Rewrite has paid takes you haven't used. Use or discard them in Rewrite before starting another. They are kept."
        : $"Finish or close {job} to see Rewrite, then use or discard its paid takes before starting another. They are kept.";
    /// <summary>Close Rewrite, Esc or the panel's X: true when it may close now. Paid takes not used or discarded yet are never
    /// disposed unasked: it asks (<see cref="CloseAsked"/>) and returns false, and nothing changes until the answer.</summary>
    internal bool RequestClose()
    {
        if (!IsOpen) return false;
        if (!HoldsPaidWork) return true;
        CloseAsked = true;
        Changed?.Invoke(this, EventArgs.Empty);
        return false;
    }
    /// <summary>Keep Working: the question goes and every paid take stays.</summary>
    internal void KeepWorking()
    {
        if (!CloseAsked) return;
        CloseAsked = false;
        Changed?.Invoke(this, EventArgs.Empty);
    }
    internal RewritePaidReviewChange? PendingPaidReviewChange { get; private set; }
    /// <summary>What the review's discard row asks while <see cref="PendingPaidReviewChange"/> waits. A thread version's question uses the
    /// count its waiting line shows (<see cref="RewriteThreadWaiting.Takes"/>, the <see cref="PaidTakeCount"/> when it was asked).</summary>
    internal RewritePaidReviewQuestion? PaidReviewQuestion => PendingPaidReviewChange is not { } pending ? null
        : Thread.Waiting is { } waiting && ReferenceEquals(waiting.Change, pending) ? RewritePaidReviewQuestion.ThreadVersion(waiting.Takes, waiting.Key.Ordinal)
        : RewritePaidReviewQuestion.Review;
    private bool DeferPaidReviewChange(Func<Task<bool>> apply, bool shorter = false)
    {
        if (!HasPaidTakes) return false;
        PendingPaidReviewChange = new(ReviewIdentity, apply, shorter);
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }
    internal void CancelPaidReviewChange()
    {
        PendingPaidReviewChange = null;
        Changed?.Invoke(this, EventArgs.Empty);
    }
    internal async Task<bool> ConfirmPaidReviewChangeAsync(RewritePaidReviewChange expected)
    {
        if (!ReferenceEquals(expected, PendingPaidReviewChange) || expected.Identity != ReviewIdentity || !ReviewIsCurrent ||
            generationWindows.Any(window => window.IsRunning || window.IsPreparing)) return false;
        PendingPaidReviewChange = null;
        await StopCandidatesAsync();
        if (!ReviewIsCurrent || expected.Identity != ReviewIdentity) return false;
        RetireGenerationWindows();
        ForgetSavedProposal();
        generatedReview = null;
        var applied = await expected.Apply();
        ReconcileGenerationWindows();
        Changed?.Invoke(this, EventArgs.Empty);
        return applied;
    }
    private readonly PatchRewriteService patchService = new(new LlmCatalog());
    private readonly RewriteScope? requestedScope;
    private ScopeRewritePlan? scopePlan;
    private IReadOnlyList<ScopeRewriteDiff.Hunk>? scopeHunks;
    private readonly Dictionary<int, TranscriptChangeState> changeStates = [];
    private readonly HashSet<int> priceOverrides = [];
    private IReadOnlyList<VoiceLabAudioTag> audioTags = [];
    internal IReadOnlyList<RewriteHunkReview> PricedVoiceHunks => takePlanReview?.VoiceHunks.Where(CanPriceHunk).ToArray() ?? [];
    /// <summary>Changes held back by their estimate before takes. Once takes are paid nothing is held back (Mac
    /// <c>blockedVoiceOrdinals</c>): a recalibrated estimate never blocks a phrase or Use.</summary>
    internal IReadOnlyList<RewriteHunkReview> BlockedVoiceHunks => HasPaidTakes ? [] : Review?.VoiceHunks.Where(hunk => hunk.Fit is { Fits: false } &&
        !CanPriceHunk(hunk) && !hunk.Ordinals.All(VoicedOrdinals.Contains)).ToArray() ?? [];
    /// <summary>Mac <c>voicedOrdinals</c>: changes whose phrase has a selected passing take that fits by length (keep source or a
    /// cut), made for the phrase's wording now. Such a change is never held back by a re-estimate (a new speaking-rate
    /// calibration), and its row shows no estimate or recovery.</summary>
    internal IReadOnlySet<int> VoicedOrdinals => generationWindows.Select((window, index) => (Window: window, Hunk: PricedVoiceHunks.ElementAtOrDefault(index), Index: index))
        .Where(item => item.Hunk is not null && !item.Window.LeftOut && item.Window.Selected is { Selectable: true } selected && item.Window.LengthFits(selected) &&
            item.Window.InputFor(selected.Id)?.Text == CurrentWording(item.Index))
        .SelectMany(item => item.Hunk!.Ordinals).ToHashSet();
    /// <summary>Whether change <paramref name="ordinal"/>'s row shows its estimate and length recovery: not once it is voiced.</summary>
    internal bool ShowsEstimate(int ordinal) => !VoicedOrdinals.Contains(ordinal);
    internal string FitFooter => BlockedVoiceHunks.Count is var count && count > 0
        ? BlockedVoiceHunks.Any(hunk => hunk.Fit is { TooLong: false })
            ? count == 1 ? "1 phrase needs wording that fits." : $"{count} phrases need wording that fits."
            : count == 1 ? "1 phrase needs a shorter wording." : $"{count} phrases need a shorter wording."
        : LearnedFromThisVideo ? "Nothing paid yet. Matched your voice from this video." : "Nothing paid yet.";
    /// <summary>The review footer: the fitted summary once automatic rounds fit every phrase, otherwise the fit status.</summary>
    /// <summary>Only before paid takes: after them the takes footer names the next step.</summary>
    internal string ReviewFooter => HasPaidTakes ? "" : WordingFitCompleted && BlockedVoiceHunks.Count == 0 && PricedVoiceHunks.Count > 0 ? FitFittedFooter : FitFooter;
    /// <summary>Ask for longer: refit this phrase, with the same consent rules as a reply.</summary>
    internal Task AskForLongerAsync(int ordinal) => BeginAutomaticWordingFitAsync(ordinal);
    internal bool HasPhrasesToPrice => PricedVoiceHunks.Count > 0 && PricedWindows.Count > 0;
    internal string GetPriceTitle
    {
        get
        {
            var count = PricedVoiceHunks.Count;
            if (generationWindows.Count == count) count = PricedWindows.Count;
            return $"Get Price · {count} " + (count == 1 ? "phrase" : "phrases");
        }
    }
    internal bool CanPriceHunk(RewriteHunkReview hunk) => hunk.Fit is { } fit &&
        (HasPaidTakes && generatedVoiceHunks.Length > 0
            ? generatedVoiceHunks.Any(previous => previous.Ordinals.SequenceEqual(hunk.Ordinals))
            : fit.Fits || hunk.Ordinals.All(priceOverrides.Contains));
    internal bool PriceItAnyway(int ordinal)
    {
        StopWordingFit();
        if (!ReviewIsCurrent || Review is null || ordinal < 1 || ordinal > Review.Diff.Hunks.Count ||
            Review.VoiceHunks.FirstOrDefault(hunk => hunk.Ordinals.Contains(ordinal) && hunk.Fit is { Fits: false }) is not { } phrase) return false;
        if (DeferPaidReviewChange(() => Task.FromResult(PriceItAnyway(ordinal)))) return false;
        SentenceReview = null;
        InvalidateProposal();
        priceOverrides.UnionWith(phrase.Ordinals);
        RefreshReview(preserveGenerations: true);
        InvalidateGenerationInputs();
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }
    internal async Task<bool> PrepareShorterAsync(int? ordinal = null)
    {
        StopWordingFit();
        if (!ReviewIsCurrent || Review is null) return false;
        var feedback = ShorterFeedback(ordinal);
        if (feedback.Count == 0) return false;
        if (DeferPaidReviewChange(() => PrepareShorterFeedbackAsync(feedback), shorter: true)) return false;
        return await PrepareShorterFeedbackAsync(feedback);
    }
    internal IReadOnlyList<VoiceRewriteTimingFeedback> ShorterFeedback(int? ordinal = null)
    {
        if (Review is null) return [];
        var hunks = BlockedVoiceHunks.Where(hunk => hunk.Fit is { TooLong: true }).Concat(ordinal is { } number
            ? Review.VoiceHunks.Where(hunk => hunk.Ordinals.Contains(number)) : []).Distinct().ToArray();
        VoiceLabTakeRow? Measured(RewriteHunkReview hunk)
        {
            var index = Array.FindIndex(generatedVoiceHunks, previous => SameVoicePhrase(previous, hunk));
            var generation = generationWindows.ElementAtOrDefault(index);
            return generation?.Selected is { Audio: not null } selected ? selected : generation?.Rows
                .Where(row => row.Audio is not null).OrderByDescending(row => row.Score).FirstOrDefault();
        }
        return hunks.Where(hunk => hunk.Fit is not null && (Measured(hunk) is { Audio: { } audio }
            ? audio.Fit is VoiceLabFitResult.ChangedDuration { ResidualSeconds: > 0 }
            : hunk.Fit is not { Fits: false, TooLong: false })).Select(hunk => new VoiceRewriteTimingFeedback(
            string.Join(" ", hunk.Hunk.SourceWordIds.Select(id => Transcript.First(word => word.Id == id).Text)),
            hunk.PatchText!, hunk.Fit!.EstimateSeconds, hunk.Fit!.SlotSeconds)
            { MeasuredSeconds = Measured(hunk) is { Audio: { } audio } ? audio.Fit.Plan.OutputFrames / (double)audio.SampleRate : null }).ToArray();
    }
    private async Task<bool> PrepareShorterFeedbackAsync(IReadOnlyList<VoiceRewriteTimingFeedback> feedback)
    {
        await StopCandidatesAsync();
        if (!ReviewIsCurrent) return false;
        await SetInstructionAsync(Instruction, shorterPhrases: feedback);
        return Prepared is not null;
    }
    internal int FocusedChange { get; private set; }
    internal Action<int>? RevealChange { get; set; }
    /// <summary>The review's Edit on a change row: the transcript focuses the change and opens its thread.</summary>
    internal Action<int>? EditReviewChange { get; set; }
    internal void FocusChange(int ordinal)
    {
        if (Review is null || ordinal < 1 || ordinal > Review.Diff.Hunks.Count || FocusedChange == ordinal) return;
        FocusedChange = ordinal;
        // Focusing a folded change again opens its thread.
        if (Thread.Folded is { } folded && folded.Ordinal != ordinal) Thread.Folded = null;
        Changed?.Invoke(this, EventArgs.Empty);
    }
    internal Func<CancellationToken, Task<bool>>? VoiceConsent { get; set; }
    internal IReadOnlyDictionary<int, TranscriptChangeState> ChangeStates => changeStates;
    internal IReadOnlyList<ScopeRewriteDiff.Hunk>? ScopeHunks => scopeHunks;
    internal IReadOnlyList<VoiceLabDiffHunk> IncludedHunks => takePlanReview?.Diff.Hunks.Where((_, index) =>
        changeStates.GetValueOrDefault(index + 1) != TranscriptChangeState.Excluded).ToArray() ?? [];
    /// <summary>False while takes generate, a Rewrite is sent or wording-fit rounds run: the proposal is then read-only.</summary>
    internal bool ReviewIsCurrent => wordingInputsCurrent && GenerationIsCurrent && !IsProposing && !IsGeneratingBatch;
    internal string ReviewIdentity => System.Text.Json.JsonSerializer.Serialize(new
    {
        Project.Id, Scope, Instruction, NewWords = reviewedWords, Diff = takePlanReview?.Diff, Metadata = scopeHunks,
        // What a review leaves out, not how it was reviewed: a kept change is included as a waiting one is, so Keep changes nothing a
        // price, a take or a deferred change reads.
        Excluded = changeStates.Where(pair => pair.Value == TranscriptChangeState.Excluded).Select(pair => pair.Key).Order().ToArray(),
        Overrides = priceOverrides.Order().ToArray(),
        Sentences = sentenceReplacements.OrderBy(pair => pair.Key).ToArray(), Local = LocalOperations()
    });

    internal bool SetChangeIncluded(int ordinal, bool included)
    {
        StopWordingFit();
        if (!ReviewIsCurrent || Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count) return false;
        if (DeferPaidReviewChange(() => Task.FromResult(SetChangeIncluded(ordinal, included)))) return false;
        InvalidateProposal();
        priceOverrides.Clear();
        automaticallyUnavailable.Remove(UnavailableKey(Review.Diff.Hunks[ordinal - 1]));
        changeStates[ordinal] = included ? TranscriptChangeState.Pending : TranscriptChangeState.Excluded;
        // A change left out has no thread (design.md §6.3 "Where").
        if (!included) ForgetThread(ordinal);
        RefreshReview();
        InvalidateGenerationInputs();
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    /// <summary>Keep (the transcript's Keep, Ctrl+Enter, "✓ That's it, keep it"; Mac <c>keepChange</c>): the change is kept, and a kept
    /// change has no thread (design.md §6.3.5). It stays included, priced and voiced as it was. Keeping a waiting change changes nothing a
    /// price or a take reads, so paid takes stay; keeping one left out includes it again, which asks first with paid takes. The focus moves
    /// to the next waiting change. Nothing changes in the project: Windows applies every change at Use.</summary>
    internal bool KeepChange(int ordinal)
    {
        StopWordingFit();
        if (!ReviewIsCurrent || Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count) return false;
        var state = changeStates.GetValueOrDefault(ordinal);
        if (state == TranscriptChangeState.Kept) return false;
        var including = state == TranscriptChangeState.Excluded;
        if (including && DeferPaidReviewChange(() => Task.FromResult(KeepChange(ordinal)))) return false;
        if (including) { InvalidateProposal(); priceOverrides.Clear(); }
        automaticallyUnavailable.Remove(UnavailableKey(Review.Diff.Hunks[ordinal - 1]));
        changeStates[ordinal] = TranscriptChangeState.Kept;
        ForgetThread(ordinal);
        if (including) { RefreshReview(); InvalidateGenerationInputs(); }
        AdvanceFocus(ordinal);
        Announce($"Kept change {ordinal}");
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    /// <summary>Undo (the transcript's Undo, Ctrl+Backspace; Mac <c>excludeChange</c>): a waiting or kept change is left out, with no thread,
    /// and the focus moves to the next waiting change. Including it again in the review brings it back to waiting, with a new thread.</summary>
    internal bool UndoChange(int ordinal)
    {
        if (Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count ||
            changeStates.GetValueOrDefault(ordinal) == TranscriptChangeState.Excluded || !SetChangeIncluded(ordinal, false)) return false;
        AdvanceFocus(ordinal);
        Announce($"Change {ordinal} keeps its recorded words");
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    /// <summary>The transcript moves its focus with the review's (Keep and Undo move it to the next waiting change).</summary>
    internal Action<int>? ReviewFocusMoved { get; set; }

    /// <summary>After Keep or Undo (Mac <c>advanceFocus</c>): the next waiting change the transcript shows, in its order and wrapping.</summary>
    private void AdvanceFocus(int ordinal)
    {
        if (Review is not { } review) return;
        var order = TranscriptProposalPresentation.From(review.Diff, Source, Editor.Words, InsertionAfter, changeStates).Hunks
            .OrderBy(hunk => hunk.Anchor).ThenBy(hunk => hunk.Ordinal).Select(hunk => hunk.Ordinal).ToList();
        var start = order.IndexOf(ordinal);
        var next = Enumerable.Range(1, order.Count).Select(step => order[(start + step + order.Count) % order.Count])
            .FirstOrDefault(candidate => candidate != ordinal && changeStates.GetValueOrDefault(candidate) == TranscriptChangeState.Pending);
        if (next == 0) return;
        FocusChange(next);
        ReviewFocusMoved?.Invoke(next);
    }

    /// <summary>A kept or left-out change has no thread: its stored thread and its input go.</summary>
    private void ForgetThread(int ordinal)
    {
        threads.Remove(ordinal);
        Thread.Leave(new(ProposalRevision, ordinal));
    }

    internal bool SetChangesIncluded(IReadOnlyList<int> ordinals, bool included)
    {
        StopWordingFit();
        if (!ReviewIsCurrent || Review is null || ordinals.Count == 0 || ordinals.Any(ordinal => ordinal <= 0 || ordinal > Review.Diff.Hunks.Count)) return false;
        var captured = ordinals.ToArray();
        if (DeferPaidReviewChange(() => Task.FromResult(SetChangesIncluded(captured, included)))) return false;
        foreach (var ordinal in captured) SetChangeIncluded(ordinal, included);
        return true;
    }

    /// <summary>The local rediff of one change's words: the change becomes the hunks its new words make against its recorded words (none
    /// for the recorded words, so it leaves the proposal), and the review, fit and cost are worked out again. Nothing is sent.</summary>
    internal bool EditChange(int ordinal, string text) => EditChange(ordinal, text, wholeChange: false) != RewriteThreadApply.Failed;

    /// <summary>A thread version, Claude's or your own words, as the change's words for Keep (Mac <c>acceptThreadWords</c>): the local
    /// rediff, kept as the change's one hunk so its thread and ordinal stay. Words that differ in more than one place become one voice hunk
    /// over the change's recorded words, as the Mac voices a change of several parts; the recorded words leave the change out.</summary>
    internal RewriteThreadApply AcceptThreadWords(int ordinal, string text) => EditChange(ordinal, text, wholeChange: true);

    private RewriteThreadApply EditChange(int ordinal, string text, bool wholeChange)
    {
        StopWordingFit();
        if (!ReviewIsCurrent || Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count) return RewriteThreadApply.Failed;
        if (DeferPaidReviewChange(() => Task.FromResult(EditChange(ordinal, text, wholeChange) != RewriteThreadApply.Failed))) return RewriteThreadApply.Failed;
        var hunk = Review.Diff.Hunks[ordinal - 1];
        try
        {
            var sourceIds = hunk.SourceWordIds.ToHashSet(StringComparer.Ordinal);
            var tags = VoiceLabAudioTags.Reanchored(hunk.AudioTags, string.Join(" ", hunk.NewTokens), text);
            var local = VoiceLabWordDiff.Diff(Source.Where(word => sourceIds.Contains(word.Id)).ToArray(), text, tags);
            var proposals = scopeHunks ?? Review.Diff.Hunks.Select(change => new ScopeRewriteDiff.Hunk(change, null, [], [], false)).ToArray();
            var metadata = proposals[ordinal - 1];
            var replacements = local.Hunks.Select(change => metadata with
            {
                Diff = change with { SourceStartIndex = change.SourceStartIndex + hunk.SourceStartIndex,
                    SourceEndIndex = change.SourceEndIndex + hunk.SourceStartIndex, AnchorSeconds = change.AnchorSeconds ?? hunk.AnchorSeconds }
            }).ToArray();
            if (wholeChange && replacements.Length > 0 && !(replacements.Length == 1 && replacements[0].Diff.SourceWordIds.SequenceEqual(hunk.SourceWordIds, StringComparer.Ordinal)))
                replacements = [metadata with { Diff = new VoiceLabDiffHunk(VoiceLabDiffHunkKind.Voice, hunk.SourceWordIds, EditingAlgorithms.SplitWords(text), [],
                    hunk.AbsorbedItemIds, [], hunk.SourceStartIndex, hunk.SourceEndIndex, hunk.AnchorSeconds) { AudioTags = tags } }];
            var dispositions = changeStates.ToArray();
            if (ProposalRevision != 0) editedProposal = true;
            InvalidateProposal();
            priceOverrides.Clear();
            scopeHunks = proposals.Take(ordinal - 1).Concat(replacements).Concat(proposals.Skip(ordinal)).ToArray();
            changeStates.Clear();
            foreach (var pair in dispositions.Where(pair => pair.Key != ordinal))
                changeStates[pair.Key < ordinal ? pair.Key : pair.Key + replacements.Length - 1] = pair.Value;
            if (replacements.Length == 0) DropThread(ordinal);
            else if (replacements.Length > 1)
                foreach (var pair in threads.Where(pair => pair.Key > ordinal).OrderByDescending(pair => pair.Key).ToArray())
                { threads.Remove(pair.Key); threads[pair.Key + replacements.Length - 1] = pair.Value; }
            NewWords = string.Join(" ", ReviewDiff().Ops.Where(operation => operation.NewToken is not null).Select(operation => operation.NewToken));
            RefreshReview();
            InvalidateGenerationInputs();
            Changed?.Invoke(this, EventArgs.Empty);
            return replacements.Length == 0 ? RewriteThreadApply.LeftOut : RewriteThreadApply.Applied;
        }
        catch (VoiceLabWordDiffException error) { reviewProblem = Refusal(error); Changed?.Invoke(this, EventArgs.Empty); return RewriteThreadApply.Failed; }
    }

    internal VoiceLabWordDiffResult ReviewDiff()
    {
        if (scopeHunks is null) return VoiceLabWordDiff.Diff(Source, reviewedWords, audioTags);
        var tokens = Source.Where(word => word.Kind == WordKind.Word).SelectMany(word =>
            EditingAlgorithms.SplitWords(word.Text).Select(token => (Word: word, Token: token))).ToArray();
        List<VoiceLabDiffOp> operations = [];
        var cursor = 0;
        foreach (var proposal in scopeHunks)
        {
            var hunk = proposal.Diff;
            while (cursor < hunk.SourceStartIndex)
            {
                var item = tokens[cursor++];
                operations.Add(new(VoiceLabDiffOpKind.Equal, item.Word.Id, item.Token, item.Token));
            }
            var owners = hunk.SourceWordIds.ToHashSet(StringComparer.Ordinal);
            var local = VoiceLabWordDiff.Diff(Source.Where(word => owners.Contains(word.Id)).ToArray(), string.Join(" ", hunk.NewTokens));
            operations.AddRange(local.Ops);
            cursor = hunk.SourceEndIndex;
        }
        while (cursor < tokens.Length)
        {
            var item = tokens[cursor++];
            operations.Add(new(VoiceLabDiffOpKind.Equal, item.Word.Id, item.Token, item.Token));
        }
        return new(operations, scopeHunks.Select(hunk => hunk.Diff).ToArray());
    }

    private IReadOnlyList<VoiceLabAudioTag> ReviewAudioTags()
    {
        if (scopeHunks is null || Review is null) return audioTags;
        var result = new List<VoiceLabAudioTag>();
        var oldIndex = 0;
        var newIndex = 0;
        var next = 0;
        foreach (var operation in Review.Diff.Ops)
        {
            while (next < Review.Diff.Hunks.Count && Review.Diff.Hunks[next].SourceStartIndex == oldIndex)
            {
                result.AddRange(VoiceLabAudioTags.Shifted(Review.Diff.Hunks[next].AudioTags, newIndex));
                next++;
            }
            if (operation.Kind != VoiceLabDiffOpKind.Insert) oldIndex++;
            if (operation.Kind != VoiceLabDiffOpKind.Delete) newIndex++;
        }
        while (next < Review.Diff.Hunks.Count) result.AddRange(VoiceLabAudioTags.Shifted(Review.Diff.Hunks[next++].AudioTags, newIndex));
        return result;
    }

    /// <summary>Adds <paramref name="tag"/> before token <paramref name="beforeToken"/> of the change; the default is before the
    /// first changed word (design.md R2 "Expressions"). Click a word to move it (<see cref="MoveExpression"/>).</summary>
    internal bool AddExpression(int ordinal, string tag, int beforeToken = 0)
    {
        if (!ExpressionsEditable || Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count ||
            Review.Diff.Hunks[ordinal - 1] is not { Kind: VoiceLabDiffHunkKind.Voice } hunk || !VoiceLabAudioTags.Definitions.Any(definition => definition.Tag == tag) ||
            (Review.VoiceHunks.FirstOrDefault(phrase => phrase.Ordinals.Contains(ordinal))?.RequestAudioTags.Count ?? hunk.AudioTags.Count) >= 64) return false;
        return SetExpressions(ordinal, ShownAudioTags(ordinal).Append(new(Math.Clamp(beforeToken, 0, hunk.NewTokens.Count), tag)).ToArray());
    }
    /// <summary>Click-to-place: the expression at <paramref name="index"/> moves before token <paramref name="beforeToken"/>.</summary>
    internal bool MoveExpression(int ordinal, int index, int beforeToken)
    {
        if (!ExpressionsEditable || Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count) return false;
        var tags = ShownAudioTags(ordinal);
        if (index < 0 || index >= tags.Count) return false;
        var hunk = Review.Diff.Hunks[ordinal - 1];
        var moved = tags.Select((tag, at) => at == index ? tag with { BeforeToken = Math.Clamp(beforeToken, 0, hunk.NewTokens.Count) } : tag).ToArray();
        return !moved.SequenceEqual(tags) && SetExpressions(ordinal, moved);
    }
    internal bool RemoveExpression(int ordinal, int index)
    {
        if (!ExpressionsEditable || Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count ||
            index < 0 || index >= ShownAudioTags(ordinal).Count) return false;
        return SetExpressions(ordinal, ShownAudioTags(ordinal).Where((_, at) => at != index).ToArray());
    }
    private bool SetExpressions(int ordinal, IReadOnlyList<VoiceLabAudioTag> annotations)
    {
        StopWordingFit();
        var captured = annotations.ToArray();
        // With takes, only this phrase changes: no discard prompt, other phrases keep their paid takes.
        if (HasPaidTakes) return SetPhraseExpressions(ordinal, captured);
        if (!ReviewIsCurrent || Review is null || ordinal <= 0 || ordinal > Review.Diff.Hunks.Count) return false;
        var proposals = scopeHunks ?? Review.Diff.Hunks.Select(change => new ScopeRewriteDiff.Hunk(change, null, [], [], false)).ToArray();
        scopeHunks = proposals.Select((proposal, index) => index == ordinal - 1 ? proposal with
            { Diff = proposal.Diff with { AudioTags = captured } } : proposal).ToArray();
        if (sentenceReplacements.TryGetValue(ordinal, out var expanded)) sentenceReplacements[ordinal] = expanded with
            { AudioTags = VoiceLabAudioTags.Shifted(captured, proposals[ordinal - 1].Diff.SourceStartIndex - expanded.SourceStartIndex) };
        InvalidateProposal();
        RefreshReview(preserveGenerations: true);
        InvalidateGenerationInputs();
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }
}
