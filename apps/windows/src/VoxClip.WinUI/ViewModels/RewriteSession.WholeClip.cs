using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.VoiceLab;

namespace VoxClip.App.ViewModels;

internal enum WholeClipIntent { Revoice, RedoVoice, RedoLipSync }

internal sealed record WholeClipSelection(Project Edited, WholeClipRevoicePlan? Plan, WholeClipVoiceRecovery Recovery,
    int Revision, IReadOnlyList<EditOperation> Operations, WholeClipIntent Intent = WholeClipIntent.Revoice, WholeClipRevoiceRecord? Kept = null,
    WholeClipVoiceRecovery? LegacyRecovery = null, WholeClipVoiceRecovery? RawEdgeRecovery = null, Project? RecoveryBasis = null)
{
    internal string ClipId => Recovery.ClipId;
    internal string RecordId => Recovery.RecordId;
    internal string Identity => Recovery.Identity;
    internal SavedWholeClipVoice? ReadCheckpoint(string paidRoot)
    {
        if (WholeClipVoiceCheckpoint.Read(paidRoot, Edited.Id, Recovery.BaseKey, Identity) is { } current) return current;
        if (RawEdgeRecovery is { } raw && WholeClipVoiceCheckpoint.Read(paidRoot, Edited.Id, raw.BaseKey, raw.Identity) is { } saved &&
            RewriteSession.MatchesWholeClipCutPlan(Edited, saved.Draft, WholeClipRevoice.OutputScope(ClipId).ClipId)) return saved;
        if (LegacyRecovery is { } legacy && WholeClipVoiceCheckpoint.Read(paidRoot, Edited.Id, legacy.BaseKey, legacy.Identity) is { } old) return old;
        var basis = RecoveryBasis ?? Edited;
        if (basis.Edits.CutEdges is not { Count: > 0 }) return null;
        foreach (var candidate in WholeClipVoiceCheckpoint.ReadNewestFirst(paidRoot, Edited.Id, null))
        {
            if (candidate.Recovery is not { } info || info.RecordId != RecordId ||
                info.BaseKey == Recovery.BaseKey || info.BaseKey == RawEdgeRecovery?.BaseKey || info.BaseKey == LegacyRecovery?.BaseKey) continue;
            var previousIdentity = Intent == WholeClipIntent.RedoLipSync && Kept is { } kept
                ? PictureRedoIdentity(kept.Id, info.BaseKey, Intent.ToString()) : Identity;
            if (info.Identity == previousIdentity && RewriteSession.MatchesRawEdgeBaseKey(basis, ClipId, candidate) &&
                RewriteSession.MatchesWholeClipCutPlan(Edited, candidate.Draft, WholeClipRevoice.OutputScope(ClipId).ClipId)) return candidate;
        }
        return null;
    }

    internal IEnumerable<string> PictureIdentityFallbacks(WholeClipVoiceRecovery? savedRecovery = null)
    {
        if (Intent != WholeClipIntent.RedoLipSync || Kept is not { } kept) yield break;
        yield return PictureRedoIdentity(kept.Id, Recovery.BaseKey, "Sharper");
        foreach (var prior in new[] { RawEdgeRecovery, LegacyRecovery, savedRecovery }.OfType<WholeClipVoiceRecovery>().DistinctBy(info => info.BaseKey))
        {
            if (prior.BaseKey == Recovery.BaseKey) continue;
            yield return PictureRedoIdentity(kept.Id, prior.BaseKey, Intent.ToString());
            yield return PictureRedoIdentity(kept.Id, prior.BaseKey, "Sharper");
        }
    }

    internal static string PictureRedoIdentity(string keptId, string baseKey, string intent) =>
        RewriteSession.WholeClipHash($"picture-redo/1\n{keptId}\n{baseKey}\n{intent}");
}

internal sealed record WholeClipOffer(WholeClipSelection Selection, WholeClipLipsync Model, decimal VoicePrice, WholeClipPictureApproval Picture,
    string Disclosure, Func<WholeClipOffer, IProgress<string>, CancellationToken, Task<VoiceLabEditCommand.AcceptWholeClip>> Execute);

internal sealed partial class RewriteSession
{
    private Func<WholeClipSelection, WholeClipLipsync, CancellationToken, Task<WholeClipOffer>>? wholeClipPrice;
    private Func<Project, string, bool, CancellationToken, Task>? wholeClipPreview;
    private Func<string, string?, IEnumerable<SavedWholeClipVoice>>? wholeClipRestore;
    private Action<string>? wholeClipValidateUse;
    private CancellationTokenSource? wholeClipWork;
    private readonly VoiceLabDispatchGate wholeClipGate = new();
    private WholeClipSelection? wholeClipSelection;
    private WholeClipSelection? sendingWholeClip;
    internal WholeClipOffer? WholeClipPrice { get; private set; }
    internal WholeClipIntent? SelectedWholeClipIntent { get; private set; }
    internal VoiceLabEditCommand.AcceptWholeClip? WholeClipReview { get; private set; }
    internal SavedWholeClipVoice? WholeClipVoice { get; private set; }
    internal string WholeClipStatus { get; private set; } = "";
    internal bool WholeClipBusy => wholeClipWork is not null;
    internal bool HoldsWholeClipWork => WholeClipVoice is not null || sendingWholeClip is not null;
    private string WholeClipScopeId => Scope.ClipId ?? WholeClipRevoice.FullTakeId;
    internal bool OffersWholeClip => InsertionAfter is null;
    internal WholeClipRevoiceRecord? KeptWholeClip => Editor.Project.VoiceLab.WholeClipRevoices?.LastOrDefault(record =>
        record.ClipId == WholeClipScopeId && record.SegmentIds.Any(id => Editor.Project.VoiceLab.Segments.Any(segment => segment.Id == id && segment.Enabled)));
    internal bool CanRestoreWholeClip => wholeClipRestore is not null && OffersWholeClip && GenerationIsCurrent;
    internal Action? WholeClipApplied { get; set; }
    internal string? WholeClipScriptText => WholeClipPrice?.Selection.Recovery.Script ?? wholeClipSelection?.Recovery.Script;
    internal string? WholeClipBlocked => Editor.Project.Media.Source.Video is null ? "Lip sync needs a video."
        : WholeClipExceedsLimit() ? "Lip sync takes up to 5 min. Make a clip first."
        : !VoiceSpeakerCheck.WindowsNativeParityVerified ? "The Windows voice check isn't available yet."
        : wholeClipPrice is null || Envelope is null ? "Read the clip's audio before revoicing it."
        : !GenerationIsCurrent ? "The Rewrite or clip changed. Open Rewrite again to continue."
        : IsGeneratingBatch || AutoFix.Work is not null || GenerationWindows.Any(window => window.IsRunning || window.IsPreparing)
            ? "Wait for the other takes to finish."
        : WholeClipVoice is null && HasPaidTakes ? "Finish reviewing your phrase takes before revoicing the whole clip."
        : WholeClipVoice is not null && wholeClipSelection is { } saved && !WholeClipCurrent(saved) ? "The clip or voice changed. Go back to the saved voice's settings to continue."
        : WholeClipVoice is null && KeptWholeClip is null && Generation?.VoiceId is null ? "Choose your voice first."
        : null;

    private bool WholeClipExceedsLimit()
    {
        try
        {
            var edited = Editor.ProjectWithLocalOperations(Editor.Project, LocalOperations());
            var duration = VoiceLabOutputPlanner.Build(WholeClipRevoicePlan.WithoutPrevious(edited, WholeClipScopeId), Scope).Duration;
            return LipsyncRenderWindow.UploadSeconds(duration + 2) > WholeClipRevoice.MaximumClipSeconds;
        }
        catch (VoiceLabProjectException) { return false; }
    }
    internal bool WholeClipReviewCurrent => wholeClipSelection is { } selection && WholeClipCurrent(selection) && !WholeClipBusy;
    internal string? WholeClipUseBlocked => WholeClipBusy ? "Wait for the current voice step to finish."
        : WholeClipReview is null ? "Make a lip-synced take first."
        : !WholeClipReviewCurrent ? "The take or voice changed. Your paid work is saved."
        : null;
    internal string? WholeClipCompareBlocked => WholeClipBusy ? "Wait for the current voice step to finish."
        : wholeClipPreview is null ? "Preview isn't available."
        : WholeClipReviewCurrent && WholeClipReview is not null || KeptWholeClip is not null && GenerationIsCurrent ? null
        : WholeClipUseBlocked;
    internal bool WholeClipCurrent(WholeClipSelection selection) => GenerationIsCurrent && revision == selection.Revision &&
        (selection.Intent == WholeClipIntent.RedoLipSync || Generation?.VoiceId == selection.RecordId ||
            Generation?.VoiceId is null && (selection.Plan is null || selection.Kept?.ConsentRecordId == selection.RecordId)) &&
        Editor.Project.Edits.ActiveClipId == WholeClipRevoice.OutputScope(selection.ClipId).ClipId && WholeClipBaseKey(Editor.Project, selection.ClipId) == selection.Recovery.BaseKey &&
        (selection.Kept is null || KeptWholeClip?.Id == selection.Kept.Id);
    internal VoiceLabDispatchBinding WholeClipBinding() => wholeClipGate.Capture();
    internal static string WholeClipHash(string value) => Convert.ToHexStringLower(
        System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(value)));
    private static string WholeClipBaseKey(Project project, string clipId)
    {
        var id = WholeClipRevoice.OutputScope(clipId).ClipId;
        var inputs = ProjectVoiceTakeIdentity.IdentityKey(project, id is null ? RewriteScope.FullTake : RewriteScope.Clip(id), id);
        return WholeClipHash($"whole-clip-base/2\n{inputs}");
    }

    private static string WholeClipLegacyBaseKey(Project project, string clipId)
    {
        var id = WholeClipRevoice.OutputScope(clipId).ClipId;
        var inputs = ProjectVoiceTakeIdentity.RewriteInputs(project, id is null ? RewriteScope.FullTake : RewriteScope.Clip(id), id);
        var audio = project.VoiceLab.CleanAudio ?? new(VoiceLabCleanAudioMode.Off, null, null);
        return WholeClipHash(ProjectVoiceTakeIdentity.Key(inputs with { VoiceLab = inputs.VoiceLab with { CleanAudio = audio } }));
    }

    private static string WholeClipRawEdgeBaseKey(Project project, string clipId)
    {
        var id = WholeClipRevoice.OutputScope(clipId).ClipId;
        var inputs = ProjectVoiceTakeIdentity.Of(project, id is null ? RewriteScope.FullTake : RewriteScope.Clip(id), id);
        return WholeClipHash($"whole-clip-base/2\n{ProjectVoiceTakeIdentity.Key(inputs)}");
    }

    internal static bool MatchesRawEdgeBaseKey(Project basis, string clipId, SavedWholeClipVoice saved)
    {
        if (saved.Recovery is not { } info || info.ClipId != clipId) return false;
        var previous = basis with { Edits = basis.Edits with { CutEdges = saved.Draft.Edits.CutEdges } };
        return info.BaseKey == WholeClipRawEdgeBaseKey(previous, clipId);
    }

    internal void ConfigureWholeClip(Func<WholeClipSelection, WholeClipLipsync, CancellationToken, Task<WholeClipOffer>> price,
        Func<string, string?, IEnumerable<SavedWholeClipVoice>> restore, Action<string> validateUse, Func<Project, string, bool, CancellationToken, Task> preview)
    {
        wholeClipPrice = price;
        wholeClipRestore = restore;
        wholeClipValidateUse = validateUse;
        wholeClipPreview = preview;
    }

    private void CheckWholeClipCurrent()
    {
        if (sendingWholeClip is { } selection && !WholeClipCurrent(selection)) InvalidateWholeClip();
    }

    internal void InvalidateWholeClip()
    {
        wholeClipGate.Invalidate();
        wholeClipWork?.Cancel();
        WholeClipPrice = null;
    }

    internal void KeepWholeClipVoice(WholeClipSelection selection, SavedWholeClipVoice saved)
    {
        if (wholeClipSelection?.Identity != selection.Identity) WholeClipReview = null;
        wholeClipSelection = selection;
        WholeClipVoice = saved;
        Changed?.Invoke(this, EventArgs.Empty);
    }

    internal void SelectWholeClipIntent(WholeClipIntent? intent)
    {
        if (WholeClipBusy || !IsOpen || !OffersWholeClip || SelectedWholeClipIntent == intent) return;
        SelectedWholeClipIntent = intent;
        WholeClipPrice = null;
        Changed?.Invoke(this, EventArgs.Empty);
    }

    internal Task PriceWholeClipAsync(WholeClipIntent intent) => WorkWholeClipAsync(async (progress, ct) =>
    {
        if (WholeClipBlocked is not null || wholeClipPrice is null || !OffersWholeClip) return;
        WholeClipPrice = null;
        progress.Report("Checking the whole-clip price…");
        if (BuildWholeClipSelection(intent) is not { } selection) return;
        var quote = await wholeClipPrice(selection, WholeClipLipsyncValues.Standard, ct);
        if (!WholeClipCurrent(selection)) return;
        WholeClipPrice = quote;
        WholeClipStatus = "";
    });

    internal WholeClipSelection? BuildWholeClipSelection(WholeClipIntent intent)
    {
        if (Envelope is not { } envelope) return null;
        var clipId = WholeClipScopeId;
        var kept = KeptWholeClip;
        var selection = wholeClipSelection;
        var basis = Editor.Project;
        var baseKey = WholeClipBaseKey(basis, clipId);
        WholeClipVoiceRecovery? Prior(WholeClipVoiceRecovery recovery, string oldBaseKey, string? pictureId = null)
        {
            return oldBaseKey == baseKey ? null : recovery with { BaseKey = oldBaseKey,
                Identity = pictureId is null ? recovery.Identity : WholeClipSelection.PictureRedoIdentity(pictureId, oldBaseKey, intent.ToString()) };
        }
        if (intent == WholeClipIntent.RedoLipSync)
        {
            if (kept is null) return null;
            var recovery = new WholeClipVoiceRecovery(baseKey, WholeClipSelection.PictureRedoIdentity(kept.Id, baseKey, intent.ToString()),
                clipId, kept.ConsentRecordId, kept.Script);
            selection = new(basis, null, recovery, revision, [], intent, kept,
                Prior(recovery, WholeClipLegacyBaseKey(basis, clipId), kept.Id), Prior(recovery, WholeClipRawEdgeBaseKey(basis, clipId), kept.Id), basis);
        }
        else if (intent == WholeClipIntent.RedoVoice || selection is null || WholeClipVoice is null || !WholeClipCurrent(selection))
        {
            if ((Generation?.VoiceId ?? kept?.ConsentRecordId) is not { } recordId) return null;
            var operations = LocalOperations();
            var edited = Editor.ProjectWithLocalOperations(basis, operations);
            var plan = WholeClipRevoicePlan.Create(edited, clipId, envelope, IncludedHunks.Where(hunk => hunk.Kind == VoiceLabDiffHunkKind.Voice).ToArray());
            var identity = plan.Identity(recordId, edited.Media.Source.ContentKey, synthesisModel, edited.Edits.PauseThresholdSeconds);
            if (kept is not null && intent == WholeClipIntent.RedoVoice) identity = WholeClipHash($"voice-redo/1\n{kept.Id}\n{identity}");
            var recovery = new WholeClipVoiceRecovery(baseKey, identity, clipId, recordId, plan.Script.Text)
            {
                RewriteDraft = draftId is { } id && ProposalRevision != 0 && takePlanReview is { } proposal && draftStore is { } store
                    ? new(id, SkippedWholeClipChanges(proposal)) { SnapshotKey = store.SnapshotKey(CaptureReview(proposal)) } : null,
            };
            selection = new(edited, plan, recovery, revision, operations, intent, kept,
                Prior(recovery, WholeClipLegacyBaseKey(basis, clipId)), Prior(recovery, WholeClipRawEdgeBaseKey(basis, clipId)), basis);
        }
        return selection;
    }

    internal Task RestoreWholeClipAsync() => WorkWholeClipAsync((_, _) =>
    {
        if (!CanRestoreWholeClip) return Task.CompletedTask;
        const string noMatch = "No unused whole-clip voice matches this clip as edited.";
        var clipId = WholeClipScopeId;
        var basis = Editor.Project;
        var baseKey = WholeClipBaseKey(basis, clipId);
        var knownKeys = new[] { baseKey, WholeClipRawEdgeBaseKey(basis, clipId), WholeClipLegacyBaseKey(basis, clipId) }.Distinct().ToArray();
        var savedScope = clipId == WholeClipRevoice.FullTakeId ? RewriteScope.FullTake : RewriteScope.Clip(clipId);
        IEnumerable<SavedWholeClipVoice> Candidates()
        {
            if (wholeClipRestore is not { } restore) yield break;
            foreach (var key in knownKeys)
                foreach (var saved in restore(basis.Id, key))
                    if (saved.Recovery?.BaseKey == key) yield return saved;
            foreach (var saved in restore(basis.Id, null))
            {
                if (saved.Recovery is { } info && !knownKeys.Contains(info.BaseKey) && MatchesRawEdgeBaseKey(basis, clipId, saved)) yield return saved;
            }
        }
        foreach (var saved in Candidates())
        {
            if (saved.Recovery is not { } info || info.ClipId != clipId ||
                saved.SegmentIds.Any(id => basis.VoiceLab.Segments.Any(segment => segment.Id == id))) continue;

            var savedEdits = ProjectVoiceTakeIdentity.RewriteInputs(saved.Draft, savedScope, savedScope.ClipId).Edits;
            var addedCuts = savedEdits.CutWordIds.Except(basis.Edits.CutWordIds, StringComparer.Ordinal).ToArray();
            List<EditOperation> operations = [];
            if (addedCuts.Length > 0) operations.Add(new EditOperation.SetWordCuts(addedCuts, true));
            foreach (var (id, text) in savedEdits.Corrections)
                if (basis.Edits.Corrections.GetValueOrDefault(id) != text) operations.Add(new EditOperation.Correct(id, text));
            var edited = Editor.ProjectWithLocalOperations(basis, operations);
            if (info.BaseKey != baseKey && !MatchesWholeClipCutPlan(edited, saved.Draft, savedScope.ClipId)) continue;
            if (Generation?.VoiceId is { } selected && selected != info.RecordId)
            {
                WholeClipStatus = "Choose the voice the saved clip was made with. Nothing was sent.";
                return Task.CompletedTask;
            }
            KeepWholeClipVoice(new(edited, null, info with { BaseKey = baseKey }, revision, operations,
                LegacyRecovery: info.BaseKey == baseKey ? null : info), saved);
            WholeClipStatus = "Your voice is saved. Play it before continuing lip sync.";
            return Task.CompletedTask;
        }
        WholeClipStatus = noMatch;
        return Task.CompletedTask;
    });

    internal static bool MatchesWholeClipCutPlan(Project edited, Project draft, string? clipId)
    {
        static EditPlan? Plan(Project project, string? clipId)
        {
            if (EditingEngine.FromProject(project) is not { } state ||
                clipId is not null && !state.Clips.Any(clip => clip.Id == clipId)) return null;
            var rate = state.ProjectClock?.SampleRate ?? project.Media.Source.Audio?.SampleRate ?? 48000;
            return EditingEngine.BuildPlan(state with { ActiveClipId = clipId }, project.Media.Source.DurationSeconds, rate);
        }

        return Plan(edited, clipId) is { } current && Plan(draft, clipId) is { } saved &&
            current.SampleRate == saved.SampleRate && current.Kept.SequenceEqual(saved.Kept);
    }

    internal Task MakeWholeClipAsync() => WorkWholeClipAsync(async (progress, ct) =>
    {
        if (WholeClipPrice is not { } price || WholeClipBlocked is not null || !WholeClipCurrent(price.Selection)) return;
        WholeClipPrice = null;
        sendingWholeClip = price.Selection;
        var result = await price.Execute(price, progress, ct);
        if (!WholeClipCurrent(price.Selection)) return;
        wholeClipSelection = price.Selection;
        WholeClipReview = result;
        WholeClipStatus = "Lip sync is ready. Compare it with the original before you use it.";
    });

    internal Task PlayWholeClipAsync(bool original, bool voiceOnly = false) => WorkWholeClipAsync(async (_, ct) =>
    {
        if (wholeClipPreview is null) return;
        var clipId = WholeClipScopeId;
        if (original && GenerationIsCurrent)
        {
            await wholeClipPreview(new VoiceLabEditCommand.RestoreOriginalRecording(clipId).ApplyingTo(Editor.Project), clipId, false, ct);
            return;
        }
        if (wholeClipSelection is not { } selection || !WholeClipCurrent(selection))
        {
            if (!voiceOnly && KeptWholeClip is not null && GenerationIsCurrent) await wholeClipPreview(Editor.Project, clipId, false, ct);
            return;
        }
        var edited = Editor.ProjectWithLocalOperations(Editor.Project, selection.Operations);
        if (!voiceOnly && WholeClipReview is { } result) await wholeClipPreview(result.ApplyingTo(edited), clipId, false, ct);
        else if (!voiceOnly && KeptWholeClip is not null) await wholeClipPreview(Editor.Project, clipId, false, ct);
        else if (voiceOnly && WholeClipVoice is { } saved)
            await wholeClipPreview(WholeClipRevoiceDraft.Voice(edited, clipId, saved.Voice(selection.RecordId)), clipId, true, ct);
    });

    private WholeClipSkippedChange[] SkippedWholeClipChanges(RewriteReview proposal) =>
        SavedChanges(proposal).Select((change, index) => (Change: change, Ordinal: index + 1))
            .Where(item => item.Change.State == "excluded" && automaticallyUnavailable.Contains(UnavailableKey(item.Change.Hunk)))
            .Select(item => new WholeClipSkippedChange(item.Change with { State = "pending" }, item.Ordinal)).ToArray();

    internal void ApplyWholeClip(bool voiceOnly)
    {
        if (!WholeClipReviewCurrent || wholeClipSelection is not { } selection) return;
        var clipId = selection.ClipId;
        try { wholeClipValidateUse?.Invoke(selection.RecordId); }
        catch (Exception error) when (error is not OutOfMemoryException)
        {
            WholeClipStatus = "Consent for the saved voice couldn't be verified. Your paid work is saved.";
            Changed?.Invoke(this, EventArgs.Empty);
            return;
        }
        var review = WholeClipReview;
        var saved = WholeClipVoice;
        var intent = SelectedWholeClipIntent;
        var status = WholeClipStatus;
        var finishesProposal = selection.Plan is not null && ProposalRevision != 0 && takePlanReview is not null;
        var recovered = selection.Plan is null ? selection.Recovery.RewriteDraft : null;
        var recoveredDraft = recovered?.SnapshotKey is { } snapshot && draftStore is { } store &&
            store.Load(Editor.Project, DateTimeOffset.UtcNow) is { } origin && origin.DraftId == recovered.DraftId &&
            store.SnapshotKey(origin) == snapshot ? origin : null;
        var skipped = finishesProposal && takePlanReview is { } proposal ? SkippedWholeClipChanges(proposal)
            : recoveredDraft is not null ? recovered!.Skipped : [];
        var remaining = skipped.Select(item => (item.Change, item.Ordinal)).ToArray();
        var typedWording = finishesProposal ? DraftOwnWords() : recoveredDraft?.OwnWordsByPhrase?.ToArray() ?? [];
        var finish = CaptureFinish(session =>
        {
            if (finishesProposal && remaining.Length > 0)
            {
                foreach (var (change, ordinal) in remaining)
                {
                    session.changeStates[ordinal] = TranscriptChangeState.Excluded;
                    session.automaticallyUnavailable.Add(UnavailableKey(change.Hunk));
                }
                session.RefreshReview(preserveGenerations: true);
            }
            session.wholeClipSelection = selection with { Revision = session.revision };
            session.SelectedWholeClipIntent = intent;
            session.WholeClipReview = review;
            session.WholeClipVoice = saved;
            session.WholeClipStatus = status;
        });
        bool applied;
        committingReviewedTakes = true;
        try
        {
            applied = Editor.ApplyRewriteFinish(finish, () => !voiceOnly && review is not null
                ? Editor.ApplyVoiceLab(review, Editor.Project, selection.Operations)
                : saved is not null && Editor.ApplyVoiceLab(new VoiceLabEditCommand.AcceptWholeClipVoice(saved.Voice(selection.RecordId), clipId), Editor.Project, selection.Operations));
        }
        finally { committingReviewedTakes = false; }
        if (applied)
        {
            SavedRewriteProposal? remainder = null;
            if (finishesProposal || recoveredDraft is not null)
            {
                suppressProposalWrite = true;
                if (remaining.Length == 0) ForgetDraft(recoveredDraft?.DraftId);
                else if (RebaseRemainingVoiceDraft(Editor.Project, remaining, typedWording, Guid.NewGuid(), recoveredDraft) is { } draft)
                    remainder = SaveRebasedDraft(draft);
            }
            Dispose();
            finish?.Complete(Editor.Project, remainder);
            WholeClipApplied?.Invoke();
        }
        else { WholeClipStatus = "This take can't go into the clip as edited. Your paid work is saved."; Changed?.Invoke(this, EventArgs.Empty); }
    }

    internal void BackToMyRecording()
    {
        if (WholeClipBusy || KeptWholeClip is null || !GenerationIsCurrent) return;
        if (Editor.ApplyVoiceLab(new VoiceLabEditCommand.RestoreOriginalRecording(WholeClipScopeId), Editor.Project))
        { Dispose(); WholeClipApplied?.Invoke(); }
    }

    private async Task WorkWholeClipAsync(Func<IProgress<string>, CancellationToken, Task> work)
    {
        if (WholeClipBusy || !IsOpen) return;
        using var token = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        wholeClipWork = token;
        var progress = new Progress<string>(line =>
        {
            if (!ReferenceEquals(wholeClipWork, token) || token.IsCancellationRequested) return;
            WholeClipStatus = line;
            Changed?.Invoke(this, EventArgs.Empty);
        });
        Changed?.Invoke(this, EventArgs.Empty);
        try { await work(progress, token.Token); }
        catch (OperationCanceledException) { WholeClipStatus = ""; }
        catch (FalLipsyncException error)
        {
            WholeClipStatus = error.Code switch
            {
                FalLipsyncError.MissingKey => "Add a fal.ai key in Settings → Providers & Keys to lip sync the clip.",
                FalLipsyncError.ApprovalRequired => "The lip-sync price or account changed. Check the price again. Your voice is saved if it was made.",
                FalLipsyncError.SubmissionUnconfirmed => "fal.ai may have accepted the request. Check your fal.ai account. VoxClip won't send it again.",
                _ when error.UploadStage is not null => "The upload didn't finish. fal.ai didn't charge for this lip sync. Your voice and any earlier paid picture are saved.",
                _ => "fal.ai couldn't finish the lip sync. Your voice and any paid picture are saved.",
            };
        }
        catch (VoiceLabException error) { WholeClipStatus = error.Detail ?? "The voice step couldn't finish. Any paid takes are saved."; }
        catch (RewriteGenerationException error) { WholeClipStatus = error.Message; }
        catch (Exception error) when (error is not OutOfMemoryException)
        { WholeClipStatus = "Whole-clip revoice couldn't finish. Your edits and any paid work are saved."; }
        finally { sendingWholeClip = null; wholeClipWork = null; Changed?.Invoke(this, EventArgs.Empty); }
    }
}
