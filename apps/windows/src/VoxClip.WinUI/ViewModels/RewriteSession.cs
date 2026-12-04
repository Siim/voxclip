using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed record RewriteConnector(ILlmConnector Connector, string Model, string Name, string Group, string Plan);

/// <summary>What a take run reads from the source track (voice-lab.md §8.7–8.9): a track of <paramref name="Frames"/> frames at
/// <paramref name="SampleRate"/>, the window, its §8.9.2 lendable silences, which the fit can borrow, and the transcript the
/// room-tone search reads. <see cref="VoiceLabSourceAudio.RewriteSourceAsync"/> answers it at any length.</summary>
internal sealed record RewriteSourceRequest(long Frames, int SampleRate, VoiceLabWindow Window, double? IncomingSilence, double? OutgoingSilence,
    IReadOnlyList<TimedWord> Items)
{
    /// <summary>A reader that hands each request's fields to <paramref name="decode"/> in their places, for the media at
    /// <paramref name="source"/> when the request is read. The Editor passes <see cref="VoiceLabSourceAudio.RewriteSourceAsync"/>.</summary>
    internal static RewriteSourceReader Reader(Func<string> source, RewriteSourceDecoder decode) => (request, ct) =>
        decode(source(), request.Frames, request.SampleRate, request.Window, request.IncomingSilence, request.OutgoingSilence, request.Items, ct);
}

/// <summary>Reads a <see cref="RewriteSourceRequest"/>: the regions a take run reads, at absolute frames, and the whole track's envelope.</summary>
internal delegate Task<(VoiceLabSourceExcerpt Excerpt, AudioEnvelope Envelope)> RewriteSourceReader(RewriteSourceRequest request, CancellationToken ct);

/// <summary>The parameters of <see cref="VoiceLabSourceAudio.RewriteSourceAsync"/>, by name and in order.</summary>
internal delegate Task<(VoiceLabSourceExcerpt Excerpt, AudioEnvelope Envelope)> RewriteSourceDecoder(string source, long frames, int sampleRate,
    VoiceLabWindow window, double? incomingSilence, double? outgoingSilence, IReadOnlyList<TimedWord> items, CancellationToken ct);

internal sealed partial class RewriteSession : IDisposable
{
    private readonly VoiceRewriteService service = new(new LlmCatalog());
    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource? sending;
    private CancellationTokenSource? confirming;
    private IDisposable? proposalLease;
    private bool dispatched;
    private VoiceRewriteRequest? request;
    private int revision;
    private bool estimateShown;
    private readonly VoiceLabPriceCatalog? prices;
    /// <summary>New Rewrite phrases always use Eleven v4; takes already made keep their receipts' models.</summary>
    private const string synthesisModel = VoiceLabWordingFit.ModelId;
    private Func<CancellationToken, Task<bool>>? consent;
    private readonly Func<bool> connectorIsCurrent;
    private Func<bool> contextIsCurrent = () => true;
    private bool requireLocalConsent;
    private CliSignIn? preparedSignIn;
    private bool BillingCurrent => Connector?.Group != "cli" || preparedSignIn is not null &&
        preparedSignIn == SignIn((Connector.Connector as LlmConnector)?.CliDetection);
    private string proposalProblem = "";
    private string reviewProblem = "";
    internal EditorViewModel Editor { get; }
    /// <summary>The project the session reads. An edit outside what the Rewrite reads (captions, export, the clip style, music,
    /// another clip) moves it on to the edited project and keeps the session (<see cref="EditorChanged"/>), as the Mac's
    /// <c>RewriteSession.move</c> does.</summary>
    internal Project Project { get; private set; }
    internal IReadOnlyList<TimedWord> Transcript { get; private set; }
    internal IReadOnlyList<TimedWord> Source { get; private set; }
    internal VoiceLabOutputScope Scope { get; }
    internal AudioEnvelope? Envelope { get; }
    internal RewriteConnector? Connector { get; }
    internal int? InsertionAfter { get; }
    internal bool IsOpen { get; private set; } = true;
    internal bool IsProposing { get; private set; }
    internal int ProposalRevision { get; private set; }
    internal string Instruction { get; private set; } = "";
    private string reviewedWords = "";
    internal string NewWords { get => wordingInputsCurrent ? reviewedWords : ""; private set => reviewedWords = value; }
    internal string Problem => proposalProblem.Length > 0 ? proposalProblem : reviewProblem;
    internal VoiceLabPreparedAction? Prepared { get; private set; }
    internal VoiceLabCostPresentationResult? Estimate { get; private set; }
    private string ProposalTitle => HasRestoredProposal ? "Rewrite Again" : "Rewrite";
    internal string ProposalButton => Estimate is null || Connector?.Group == "cli" ? ProposalTitle :
        Connector?.Group == "local" ? ProposalTitle + " · No charge" : VoiceLabCostPresentation.ButtonTitle(ProposalTitle, null, Estimate);
    internal string EstimateCopy => Estimate?.Text is { Length: > 0 } text ? text : Prepared is null ? "" : "No charge.";
    internal bool CanPropose => IsOpen && !IsProposing && !WholeClipBusy && !Editor.Busy && !Editor.IsLeaving && !Editor.IsReadOnly &&
        wordingInputsCurrent && ReferenceEquals(Project, Editor.Project) && connectorIsCurrent() && contextIsCurrent() && BillingCurrent && estimateShown && Prepared is not null;
    internal void ConfigureInlineConsent(Func<CancellationToken, Task<bool>> authorize, Func<bool>? contextCurrent = null, bool localConsent = false)
    { consent = authorize; contextIsCurrent = contextCurrent ?? (() => true); requireLocalConsent = localConsent; }
    internal string Header { get; }
    private RewriteReview? takePlanReview;
    internal RewriteReview? Review { get => wordingInputsCurrent ? takePlanReview : null; private set => takePlanReview = value; }
    internal string? LocalAction => wordingInputsCurrent && IncludedHunks.Count > 0 && IncludedHunks.All(hunk => hunk.Kind != VoiceLabDiffHunkKind.Voice)
        ? IncludedHunks.Any(hunk => hunk.Kind == VoiceLabDiffHunkKind.TextOnly) ? "Apply Correction" : "Apply Cuts" : null;
    internal string SendLine => Connector?.Group switch
    {
        "apiKey" => $"Sends these {Source.Count(word => word.Kind == WordKind.Word)} words to {Connector.Name} with your key.",
        "cli" => $"Sends these {Source.Count(word => word.Kind == WordKind.Word)} words through {Connector.Name} with your sign-in. " +
            (SignIn((Connector.Connector as LlmConnector)?.CliDetection) switch
            {
                CliSignIn.Plan => $"Counts toward your {Connector.Plan}.",
                CliSignIn.ApiKey => $"Billed to the API key {Connector.Name} is signed in with.",
                _ => "Check the connector's sign-in method before sending."
            }),
        "local" => "Runs on this PC. Nothing leaves it.",
        _ => $"Choose a connector in Settings → {SettingsSections.ProvidersAndKeys}."
    };
    internal event EventHandler? Changed;
    internal RewriteGeneration? Generation { get; private set; }
    /// <summary>voice-lab.md §6.5.2: the speaker check is calibrated, but not for this project's language, so no voice made from here
    /// could be listed in it (<see cref="VoiceLabSession.VoicesUnavailable"/>). With no voice listed, the voice row explains instead
    /// of offering Create Your Voice… or voice discovery.</summary>
    internal bool VoicesUnavailable { get; }
    /// <summary>Takes may be made, checked and used: the session is open and idle and what its paid voice work is made from is as it
    /// was (<see cref="VoiceSpendCurrent"/>). The AI connector matters only for a proposal (<see cref="CanPropose"/>), never for takes.</summary>
    internal bool GenerationIsCurrent => IsOpen && VoiceSpendCurrent && !TakeWindowsMoved && !IsProposing && !WordingIsLocked && Reasking is null &&
        !Editor.Busy && !Editor.IsLeaving && !Editor.IsReadOnly && contextIsCurrent();
    /// <summary>An edit beside the scope moved the windows paid takes were made for (<see cref="EditorChanged"/>): the takes stay,
    /// but none is made or used until an undo moves the windows back (Mac <c>takeWindowsMoved</c>).</summary>
    internal bool TakeWindowsMoved { get; private set; }
    /// <summary>The scope the voice identity reads (<see cref="ProjectVoiceTakeIdentity"/>): the clip or Full take asked for, else
    /// the selection, with the clip it opened in.</summary>
    private readonly RewriteScope identityScope;
    private readonly string? identityClipId;
    /// <summary>The scope the voice identity reads, and a selection's clip: the editor keeps cut edges at its edges (editing §5.10).</summary>
    internal RewriteScope IdentityScope => identityScope;
    internal string? IdentityClipId => identityClipId;
    private string wordingInputs;
    private bool wordingInputsCurrent = true;
    /// <summary>What the paid voice work is made from as the session opened (<see cref="ProjectVoiceTakeIdentity.IdentityKey"/>).</summary>
    private string voiceIdentity;
    private Project? keyedProject;
    private string keyedIdentity = "";
    internal string? ScopeChangedHeadline => wordingInputsCurrent || HoldsPaidWork ? null : $"{ScopeDisplayName} changed";
    private string ScopeDisplayName => requestedScope?.ClipId is { } clip
        ? Editor.Clips.FirstOrDefault(row => row.Id == clip) is { } row ? $"Clip {row.Number}" : "Clip"
        : requestedScope is null ? identityScope.First == identityScope.Last ? "This word" : "These words" : "Full take";
    internal string ScopeChangedBody => $"You edited {(requestedScope is { ClipId: null } ? "the full take" : ScopeDisplayName.ToLowerInvariant())}, so these changes may no longer fit. Nothing was applied, and no takes were paid for.";
    /// <summary>A save, the tab, captions, export, the clip style, music and the rest outside what takes are made from leave this
    /// true; the scope's words, cuts, pauses and corrections, the source and clean audio make it false until they are back.</summary>
    internal bool VoiceSpendCurrent
    {
        get
        {
            if (!IsOpen) return false;
            var current = Editor.Project;
            if (!ReferenceEquals(current, keyedProject))
            {
                keyedIdentity = ProjectVoiceTakeIdentity.IdentityKey(current, identityScope, identityClipId);
                keyedProject = current;
            }
            return keyedIdentity == voiceIdentity;
        }
    }
    internal void ConfigureGeneration(RewriteGeneration generation)
    {
        generationFactory = null;
        RetireGenerationWindows();
        generation.FixedModelId = synthesisModel;
        generation.ShareVoiceChecks(VoiceChecks, 0);
        PreferVideoVoice(generation);
        generationWindows.Add(generation);
        ActiveWindow = 0;
        Generation = generation;
        Editor.SelectionChanged -= GenerationSelectionChanged;
        Editor.SelectionChanged += GenerationSelectionChanged;
        generation.InclusionChanged += GenerationInclusionChanged;
        generation.Changed += GenerationChanged;
        Changed?.Invoke(this, EventArgs.Empty);
    }
    private void GenerationInclusionChanged(object? sender, EventArgs args)
    {
        if (HasPaidTakes && takePlanReview is not null && VoiceSpendCurrent) FollowTakeWindows(!SameWindows());
    }
    private void GenerationChanged(object? sender, EventArgs args)
    {
        RememberBlocked();
        ObserveMeasuredTakes();
        AdvanceAutoFix();
        ApplyPendingExpressions();
        CheckWholeClipCurrent();
        Changed?.Invoke(this, EventArgs.Empty);
    }
    private void GenerationSelectionChanged(object? sender, EventArgs args)
    {
        foreach (var generation in generationWindows.ToArray())
            _ = generation.SelectionChangedAsync($"source:{Editor.SelectionStart}:{Editor.SelectionEnd}");
    }
    /// <summary>The take run's input for one reviewed voice window. <paramref name="source"/> reads only the regions the run
    /// needs (<see cref="RewriteSourceRequest"/>), so a source of any length works, as on the Mac.</summary>
    internal async Task<VoiceLabTakeInput?> GenerationInputAsync(string recordId, string modelId, uint seed, bool providerConsent,
        RewriteSourceReader source, CancellationToken ct, int windowIndex = 0)
    {
        if (!GenerationIsCurrent || takePlanReview is null || PricedVoiceHunks.Count == 0) return null;
        if (PricedVoiceHunks.Count > VoiceLabTakeBatch.MaximumRunPhrases) throw new RewriteGenerationException(TooManyPhrasesCopy(PricedVoiceHunks.Count));
        if (windowIndex < 0 || windowIndex >= PricedVoiceHunks.Count) return null;
        var hunk = PricedVoiceHunks[windowIndex];
        if (hunk.Window is not { } window || hunk.PatchText is not { } patch)
            throw new RewriteGenerationException(hunk.Refusal ?? "This change can't be placed in this take. Your edits are saved.");
        // A measured rewording, or the user's own words (My words), replaces the whole spoken phrase of this window; its tags
        // follow the words.
        var text = CurrentWording(windowIndex) is { } current && current != patch ? current : patch;
        var requestTags = ReferenceEquals(text, patch) ? hunk.RequestAudioTags : VoiceLabAudioTags.Reanchored(hunk.RequestAudioTags, patch, text);
        var combined = Editor.ProjectWithLocalOperations(Project, LocalOperations());
        try { VoiceLabRenderContract.ValidatePlacement(combined, Scope, window); }
        catch (VoiceLabProjectException) { throw new RewriteGenerationException("This change can't blend beside the proposed cuts. Keep more of the surrounding speech or re-record this sentence. Your edits are saved."); }
        var rate = Project.Media.Source.Audio?.SampleRate ?? throw new VoiceLabException(VoiceLabErrorKind.InvalidAudio);
        var frames = checked((long)Math.Floor(Project.Media.Source.DurationSeconds * rate + 0.5));
        // The fit can borrow this silence, so the decoded source must reach past it.
        var silence = VoiceLabWindowPlanner.LendableSilence(Project, Scope, window);
        var version = revision;
        var read = await source(new(frames, rate, window, silence.Incoming, silence.Outgoing, Transcript), ct);
        ct.ThrowIfCancellationRequested();
        if (!GenerationIsCurrent || revision != version) throw new OperationCanceledException(ct);
        var pauseWords = Transcript;
        if (Scope.ClipId is { } clipId && Project.Edits.Clips.FirstOrDefault(clip => clip.Id == clipId) is { } clip)
        {
            var first = Transcript.ToList().FindIndex(word => word.Id == clip.StartWordId);
            var last = Transcript.ToList().FindIndex(word => word.Id == clip.EndWordId);
            if (first >= 0 && last >= first) pauseWords = Transcript.Skip(first).Take(last - first + 1).ToArray();
        }
        return new VoiceLabTakeInput(text, modelId, recordId, Project.Transcript?.Language ?? "en", seed, Project.Media.Source.ContentKey,
            read.Excerpt, read.Envelope, rate, Transcript, Editor.State?.CutWordIds ?? new HashSet<string>(), window,
            silence.Incoming, silence.Outgoing, false, providerConsent,
            RewriteReview.MeasureTiming(this, combined, text, window, modelId, requestTags).Pace)
            { PauseProfile = VoiceLabPauseProfile.Measure(pauseWords.Where(word => !Project.Edits.CutWordIds.Contains(word.Id)).ToArray(), read.Envelope, 0, double.MaxValue),
                AudioTags = requestTags, ChecksGeneratedSpeaker = false };
    }

    internal RewriteSession(EditorViewModel editor, int first, int last, AudioEnvelope? envelope, RewriteConnector? connector,
        int? insertionAfter = null, VoiceLabPriceCatalog? prices = null,
        Func<CancellationToken, Task<bool>>? consent = null, Func<bool>? connectorIsCurrent = null, Func<string, bool>? speakerCalibrated = null,
        RewriteScope? scope = null, string? forClipId = null)
    {
        Editor = editor;
        Project = editor.Project;
        Transcript = editor.Words.Select(word => word.Kind == WordKind.Word ? word with { Text = editor.DisplayText(word) } : word).ToArray();
        Source = insertionAfter is null ? Transcript.Skip(first).Take(last - first + 1).ToArray() : [];
        Scope = (forClipId ?? Project.Edits.ActiveClipId) is { } clipId ? VoiceLabOutputScope.Clip(clipId) : VoiceLabOutputScope.Full;
        Envelope = envelope;
        Connector = connector;
        InsertionAfter = insertionAfter;
        this.prices = prices;
        this.consent = consent;
        this.connectorIsCurrent = connectorIsCurrent ?? (() => true);
        requestedScope = scope;
        identityScope = scope ?? RewriteScope.Selection(first, last);
        identityClipId = scope is null ? Scope.ClipId : null;
        wordingInputs = ProjectVoiceTakeIdentity.RewriteInputsKey(Project, identityScope, identityClipId);
        voiceIdentity = ProjectVoiceTakeIdentity.IdentityKey(Project, identityScope, identityClipId);
        if (scope is not null)
        {
            scopePlan = ScopeRewritePlan.Make(Project, scope, "Fix mistakes", Project.Transcript?.Language ?? "en", envelope);
            Source = scopePlan.Lines.SelectMany(line => line.Items).ToArray();
        }
        VoicesUnavailable = VoiceLabSession.VoicesUnavailable(Project.Transcript?.Language, speakerCalibrated ?? VoiceLabSession.SpeakerCalibrated);
        NewWords = string.Join(" ", Source.Where(word => word.Kind == WordKind.Word).Select(word => word.Text));
        var start = insertionAfter is { } after ? Transcript[after].End : Source.FirstOrDefault()?.Start ?? 0;
        Header = $"{Source.Count(word => word.Kind == WordKind.Word)} words at {EditorViewModel.Timecode(start)}";
        editor.SetRewriteRange(insertionAfter ?? first, insertionAfter is null ? last : insertionAfter.Value + 1);
        editor.Changed += EditorChanged;
        editor.PropertyChanged += EditorPropertyChanged;
        editor.RewriteOpened(this);
        RefreshReview();
    }

    internal async Task SetInstructionAsync(string text, bool retainFailure = false, IReadOnlyList<VoiceRewriteTimingFeedback>? shorterPhrases = null)
    {
        if (!IsOpen || !wordingInputsCurrent) return;
        if (!retainFailure) StopWordingFit();
        InvalidateProposal();
        Instruction = text;
        if (!retainFailure) InvalidateGenerationInputs();
        Prepared = null;
        Estimate = null;
        estimateShown = false;
        if (!retainFailure) proposalProblem = "";
        var current = revision;
        try
        {
            if (Connector is null) return;
            preparedSignIn = SignIn((Connector.Connector as LlmConnector)?.CliDetection);
            if (Connector.Group == "cli" && preparedSignIn is null)
            {
                proposalProblem = "Check the connector's sign-in method before sending a request.";
                return;
            }
            var words = Source.Where(word => word.Kind == WordKind.Word).ToArray();
            if (words.Length == 0 || InsertionAfter is not null)
            {
                proposalProblem = InsertionAfter is not null ? Refusal(new VoiceLabGeometryException(VoiceLabGeometryErrorCode.InsertionUnsupported))
                    : "Find the original video before rewriting speech. Your edits are saved.";
                return;
            }
            if (requestedScope is not null)
            {
                scopePlan = ScopeRewritePlan.Make(Project, requestedScope, string.IsNullOrWhiteSpace(text) ? "Fix mistakes" : text,
                    Project.Transcript?.Language ?? "en", Envelope);
                scopePlan = scopePlan with { Request = scopePlan.Request with { ShorterPhrases = shorterPhrases ?? [] } };
                var scopedAction = await patchService.PrepareAsync(scopePlan.Request, Connector.Connector, Connector.Model, lifetime.Token);
                if (!IsOpen || current != revision) return;
                Prepared = scopedAction;
                Estimate = VoiceLabCostPresentation.KindForLlmSend(Connector.Connector.Id, preparedSignIn,
                    Connector.Connector.Id is ConnectorId.ClaudeCode ? "Anthropic" : Connector.Connector.Id is ConnectorId.Codex ? "OpenAI" : Connector.Name);
                return;
            }
            // The passage's own length range, as on the Mac (passageRange): the placed window's budget, or the words' own.
            var range = PassageRange(Project, Scope, Envelope, Source, Transcript);
            var input = new VoiceRewriteRequest(Guid.NewGuid(), VoiceRewriteScope.Passage, words, text,
                Editor.State?.Transcript.Language ?? "en", range.TargetSeconds, range.MinChars, range.MaxChars)
                { ShorterPhrases = shorterPhrases ?? [], Slots = RewriteSlots(words) };
            var action = await service.PrepareAsync(input, Connector.Connector, Connector.Model, lifetime.Token);
            if (!IsOpen || current != revision) return;
            request = input;
            Prepared = action;
            Estimate = VoiceLabCostPresentation.KindForLlmSend(Connector.Connector.Id,
                preparedSignIn, Connector.Connector.Id switch
                { ConnectorId.ClaudeCode => "Anthropic", ConnectorId.Codex => "OpenAI", _ => Connector.Name });
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            if (current == revision) proposalProblem = Refusal(exception);
        }
        finally { if (IsOpen && current == revision) Changed?.Invoke(this, EventArgs.Empty); }
    }

    /// <summary>A passage request's length range (Mac <c>passageRange</c>): the placed window's budget with the silence it may borrow, or,
    /// when the passage can't be placed, the selected words' own (<see cref="VoiceLabLengthBudget.FullTake"/>). A refusal naming a
    /// Voice Lab segment is the passage's own problem and is not hidden.</summary>
    internal static VoiceLabLengthRange PassageRange(Project project, VoiceLabOutputScope scope, AudioEnvelope? envelope, IReadOnlyList<TimedWord> source,
        IReadOnlyList<TimedWord> transcript)
    {
        var rate = VoiceLabLengthBudget.Rate(transcript).CharactersPerSecond;
        if (envelope is not null && source.FirstOrDefault(word => word.Kind == WordKind.Word) is { } first &&
            source.LastOrDefault(word => word.Kind == WordKind.Word) is { } last)
        {
            try
            {
                var window = VoiceLabWindowPlanner.Place(project, scope, envelope, first.Id, last.Id);
                var silence = VoiceLabWindowPlanner.LendableSilence(project, scope, window);
                return VoiceLabLengthBudget.Passage(window, transcript, silence.Incoming, silence.Outgoing, rate);
            }
            catch (Exception error) when (error is not (VoiceLabGeometryException { Code: VoiceLabGeometryErrorCode.InvalidInput, SegmentId: not null }
                or OutOfMemoryException or OperationCanceledException)) { }
        }
        return VoiceLabLengthBudget.FullTake(source, rate);
    }

    internal static CliSignIn? SignIn(CliDetectionInfo? detection)
    {
        if (detection?.UsesApiKey == true) return CliSignIn.ApiKey;
        return detection?.AuthMethod?.ToLowerInvariant().Replace('-', '_').Replace('.', '_') is
            "oauth" or "oauth_token" or "claudeai" or "claude_ai" or "chatgpt" ? CliSignIn.Plan : null;
    }

    internal void MarkEstimateShown(VoiceLabPreparedAction action)
    {
        if (!IsOpen || !ReferenceEquals(Prepared, action) || estimateShown) return;
        estimateShown = true;
        Changed?.Invoke(this, EventArgs.Empty);
    }

    internal async Task<bool> ConfirmCostAsync(VoiceLabPreparedAction action, Func<CancellationToken, Task<bool>> confirm)
    {
        if (!CanPropose || confirming is not null || !ReferenceEquals(Prepared, action)) return false;
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        confirming = cancellation;
        var approved = false;
        try
        {
            return approved = await confirm(cancellation.Token).WaitAsync(cancellation.Token) && !cancellation.IsCancellationRequested &&
                CanPropose && ReferenceEquals(Prepared, action);
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { return false; }
        finally
        {
            if (ReferenceEquals(confirming, cancellation)) confirming = null;
            if (!approved && ReferenceEquals(Prepared, action)) CancelRewriteAgainPreparation();
        }
    }

    /// <summary>Sends the Rewrite, then fits the reply's phrases to their slots automatically (at most three free rounds, or one
    /// inline approval for a billed connector). Ask again cancels any rounds still running.</summary>
    internal async Task<bool> ProposeAsync(VoiceLabPreparedAction action, bool affirmative)
    {
        if (!CanPropose || !affirmative || !ReferenceEquals(Prepared, action) || ownsSavedProposal && HasPaidTakes) return false;
        if (ownsSavedProposal) ForgetSavedProposal();
        StopWordingFit();
        var proposed = await SendRewriteAsync(action, affirmative);
        if (proposed && IsOpen) await BeginAutomaticWordingFitAsync();
        return proposed;
    }

    private async Task<bool> SendRewriteAsync(VoiceLabPreparedAction action, bool affirmative)
    {
        if (!CanPropose || !affirmative || !ReferenceEquals(Prepared, action) || request is null && scopePlan is null || Connector is null) return false;
        using var run = Editor.LlmRuns.TryAcquire();
        if (run is null) return false;
        proposalLease = run;
        dispatched = false;
        var current = revision;
        var input = request;
        var scopedInput = scopePlan;
        sending = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var cancellation = sending;
        IsProposing = true;
        estimateShown = false;
        proposalProblem = "";
        Changed?.Invoke(this, EventArgs.Empty);
        try
        {
            if ((Connector.Group != "local" || requireLocalConsent) && (consent is null || !await consent(cancellation.Token).WaitAsync(cancellation.Token))) return false;
            if (!IsOpen || !wordingInputsCurrent || current != revision || cancellation.IsCancellationRequested || !connectorIsCurrent() || !contextIsCurrent() || !BillingCurrent ||
                !ReferenceEquals(Project, Editor.Project) || !ReferenceEquals(Prepared, action) || !ReferenceEquals(request, input) || !ReferenceEquals(scopePlan, scopedInput)) return false;
            dispatched = true;
            string resultText;
            IReadOnlyList<RewriteNextAction> nextActions;
            if (scopedInput is not null)
            {
                var patch = await patchService.ProposeAsync(scopedInput.Request, Connector.Connector, Connector.Model,
                    patchService.Approve(action, true), cancellation.Token);
                if (!IsOpen || revision != current) return false;
                scopeHunks = ScopeRewriteDiff.Hunks(scopedInput, patch);
                var edits = patch.Edits.ToDictionary(edit => edit.Line, StringComparer.Ordinal);
                resultText = string.Join(" ", scopedInput.Lines.Select(line => edits.TryGetValue(line.Label, out var edit)
                    ? edit.Text : string.Join(" ", line.Items.Where(word => word.Kind == WordKind.Word).Select(word => word.Text))));
                nextActions = patch.NextActions;
            }
            else
            {
                var result = await service.ProposeAsync(input!, Connector.Connector, Connector.Model, service.Approve(action, true), cancellation.Token);
                if (!IsOpen || revision != current) return false;
                resultText = result.ProposedText;
                audioTags = result.AudioTags;
                nextActions = result.NextActions;
            }
            changeStates.Clear();
            automaticallyUnavailable.Clear();
            priceOverrides.Clear();
            ResetWordingFit();
            AutoFix.Reset();
            ReplyNextActions = nextActions;
            ReaskProblem = ""; LastReask = null;
            ResetThreads();
            NewWords = resultText;
            preparingRewriteAgain = false;
            setAsideDraft = null;
            draftId = Guid.NewGuid();
            editedProposal = false;
            answeredInstruction = string.IsNullOrWhiteSpace(Instruction) && requestedScope is not null ? "Fix mistakes" : Instruction;
            suppressProposalWrite = false;
            RefreshReview();
            ProposalRevision++;
            return wordingInputsCurrent;
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { return false; }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            if (IsOpen && wordingInputsCurrent && revision == current) proposalProblem = Refusal(exception);
            return false;
        }
        finally
        {
            Interlocked.Exchange(ref proposalLease, null)?.Dispose();
            if (ReferenceEquals(sending, cancellation)) sending = null;
            cancellation.Dispose();
            IsProposing = false;
            if (IsOpen) InvalidateGenerationInputs();
            if (IsOpen && !RestoreMatchingSetAsideDraft(Editor.Project))
            {
                Prepared = null;
                Changed?.Invoke(this, EventArgs.Empty);
                await SetInstructionAsync(Instruction, retainFailure: true,
                    shorterPhrases: scopedInput?.Request.ShorterPhrases ?? input?.ShorterPhrases);
            }
        }
    }

    internal void Edit(string text)
    {
        if (!IsOpen || !wordingInputsCurrent) return;
        if (ownsSavedProposal && DeferPaidReviewChange(() => { Edit(text); return Task.FromResult(true); })) return;
        StopWordingFit();
        StopAutoFix();
        StopReask();
        if (ProposalRevision != 0 && text != NewWords) editedProposal = true;
        audioTags = VoiceLabAudioTags.Reanchored(ReviewAudioTags(), NewWords, text);
        InvalidateProposal();
        ResetThreads();
        scopeHunks = null;
        changeStates.Clear();
        priceOverrides.Clear();
        NewWords = text;
        RefreshReview();
        InvalidateGenerationInputs();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void RefreshReview(bool preserveGenerations = false)
    {
        // The review is built for the project as it is now, and the generation windows follow it.
        TakeWindowsMoved = false; takeWindowsMovedLine = "";
        if (!preserveGenerations) { sentenceReplacements.Clear(); SentenceReview = null; SentenceProblem = ""; ClearMeasuredWording(); pendingExpressions.Clear(); expressionNotes.Clear(); }
        reviewProblem = "";
        try
        {
            Review = RewriteReview.Build(this, prices, synthesisModel);
            automaticallyUnavailable.IntersectWith(takePlanReview!.Diff.Hunks.Select(UnavailableKey));
            // A change that can't be joined to the recording keeps its original words, and the rest are placed again without it.
            for (var pass = 0; pass < takePlanReview!.Diff.Hunks.Count && KeepUnplaceable(); pass++) Review = RewriteReview.Build(this, prices, synthesisModel);
        }
        catch (VoiceLabWordDiffException exception)
        {
            Review = null;
            reviewProblem = exception.Code == VoiceLabWordDiffErrorCode.TokenLimit ? VoiceLabPatchBudget.DisabledCopy : Refusal(exception);
        }
        ReconcileGenerationWindows(preserveGenerations);
    }

    internal bool ApplyLocalChanges()
    {
        if (!IsOpen || !wordingInputsCurrent || LocalAction is null || !ReferenceEquals(Project, Editor.Project) || Editor.Busy || Editor.IsReadOnly || Editor.IsLeaving) return false;
        var applied = Editor.ApplyRewriteFinish(CaptureFinish(), () => Editor.ApplyBatch(LocalOperations()));
        if (applied) { ForgetDraft(); ForgetSavedProposal(); Dispose(); }
        return applied;
    }

    private IReadOnlyList<EditOperation> LocalOperations()
    {
        List<EditOperation> operations = [];
        foreach (var hunk in IncludedHunks)
        {
            if (hunk.Kind == VoiceLabDiffHunkKind.Cut) operations.Add(new EditOperation.SetWordCuts(hunk.SourceWordIds, true));
            else if (hunk.Kind == VoiceLabDiffHunkKind.TextOnly)
                for (var index = 0; index < hunk.SourceWordIds.Count; index++)
                    operations.Add(new EditOperation.Correct(hunk.SourceWordIds[index], hunk.CorrectedTexts[index]));
        }
        return operations;
    }
    internal async Task<bool> ApplyTakeAsync()
    {
        var applied = await ApplyReviewedWindowsAsync();
        if (applied && IsOpen) { ForgetSavedProposal(forgetDraft: false); Dispose(); }
        return applied;
    }

    private void InvalidateProposal() { revision++; InvalidateWholeClip(); sending?.Cancel(); confirming?.Cancel(); }
    internal void SettingsChanged(bool voiceLabEnabled)
    {
        if (!voiceLabEnabled) InvalidateWholeClip();
        // Another AI connector ends what was proposed, but paid takes stay: they never read the connector.
        if (!contextIsCurrent() || !connectorIsCurrent() && !HoldsPaidWork) Dispose();
        else if (!voiceLabEnabled && Generation is not null)
        {
            generationFactory = null;
            RetireGenerationWindows();
            Changed?.Invoke(this, EventArgs.Empty);
        }
        else foreach (var generation in generationWindows.Where(window => !window.IsRequestingConsent).ToArray()) _ = generation.InputsChangedAsync();
    }
    private void EditorChanged(object? sender, EventArgs args)
    {
        if (!IsOpen || applyingMixedTextFixes || committingReviewedTakes) return;
        var next = Editor.Project;
        if (ReferenceEquals(next, Project)) return;
        var holdsPaidWork = HoldsPaidWork;
        if (!holdsPaidWork && FollowMixedTextFixHistory(next)) return;
        var wordingMatches = ProjectVoiceTakeIdentity.RewriteInputsKey(next, identityScope, identityClipId) == wordingInputs;
        if (preparingRewriteAgain && !wordingMatches && (!IsProposing || !dispatched))
            CancelRewriteAgainPreparation();
        if (!preparingRewriteAgain && setAsideDraft is not null)
        {
            RestoreMatchingSetAsideDraft(next);
            return;
        }
        if (wordingInputsCurrent && !wordingMatches) proposalInputs ??= proposalStore?.Inputs(Project);
        var wasCurrent = wordingInputsCurrent;
        wordingInputsCurrent = wordingMatches;
        if (!wordingInputsCurrent && !holdsPaidWork)
        {
            if (wasCurrent)
            {
                StopWordingFit();
                StopReask();
                RetireGenerationWindows(preserveWording: true);
                Changed?.Invoke(this, EventArgs.Empty);
            }
            return;
        }
        var placement = !ReferenceEquals(next.Edits, Project.Edits) || !ReferenceEquals(next.Transcript, Project.Transcript) ||
            !ReferenceEquals(next.Media, Project.Media);
        Project = next;
        Transcript = Editor.Words.Select(word => word.Kind == WordKind.Word ? word with { Text = Editor.DisplayText(word) } : word).ToArray();
        if ((placement || !wasCurrent) && takePlanReview is not null && (!holdsPaidWork || VoiceSpendCurrent))
        {
            if (HasPaidTakes) FollowTakeWindows(!SameWindows());
            else if (wordingInputsCurrent) { TakeWindowsMoved = false; RefreshReview(preserveGenerations: true); }
        }
        CheckWholeClipCurrent();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private bool RestoreMatchingSetAsideDraft(Project next)
    {
        if (setAsideDraft is not { } draft || draft.Inputs != DraftInputs(next)) return false;
        preparingRewriteAgain = false;
        setAsideDraft = null;
        ResetScopeInputs(next);
        wordingInputsCurrent = true;
        Prepared = null;
        Estimate = null;
        RestoreProposal(draft);
        Changed?.Invoke(this, EventArgs.Empty);
        return true;
    }

    private void ResetScopeInputs(Project next)
    {
        Project = next;
        Transcript = Editor.Words.Select(word => word.Kind == WordKind.Word ? word with { Text = Editor.DisplayText(word) } : word).ToArray();
        scopePlan = requestedScope is { } scope ? ScopeRewritePlan.Make(next, scope, "Fix mistakes", next.Transcript?.Language ?? "en", Envelope) : null;
        Source = scopePlan is not null ? scopePlan.Lines.SelectMany(line => line.Items).ToArray()
            : InsertionAfter is null ? Transcript.Skip(identityScope.First!.Value).Take(identityScope.Last!.Value - identityScope.First.Value + 1).ToArray() : [];
        wordingInputs = ProjectVoiceTakeIdentity.RewriteInputsKey(next, identityScope, identityClipId);
        voiceIdentity = ProjectVoiceTakeIdentity.IdentityKey(next, identityScope, identityClipId);
        keyedProject = null;
    }

    private bool preparingRewriteAgain;
    internal int RewriteAgainEditedChangeCount => setAsideDraft is { Edited: true } saved ? saved.Changes.Count
        : setAsideDraft is null && editedProposal ? takePlanReview?.Diff.Hunks.Count ?? 0 : 0;

    internal async Task<bool> PrepareRewriteAgainAsync(bool discardEdited = false)
    {
        if (!IsOpen || ScopeChangedHeadline is null || IsProposing || Connector is null) return false;
        if (!discardEdited && RewriteAgainEditedChangeCount > 0) return false;
        var instruction = setAsideDraft?.Instruction ?? answeredInstruction ?? Instruction;
        PersistSavedProposal();
        if (setAsideDraft is null && ProposalRevision != 0 && takePlanReview is { Diff.Hunks.Count: > 0 } review)
            setAsideDraft = new(proposalInputs ?? DraftInputs(Project), instruction, SavedChanges(review), fitKept.Order().ToArray(),
                priceOverrides.Order().ToArray(), null, 0, 0, [], reviewedWords, SavedOwnWords())
                { DraftId = draftId, Edited = editedProposal ? true : null, PartialUseRemainingPhrases = partialUseRemainingPhrases };
        draftId = null;
        restoredDraft = false;
        partialUseRemainingPhrases = null;
        editedProposal = false;
        proposalInputs = null;
        ProposalRevision = 0;
        scopeHunks = null;
        changeStates.Clear(); priceOverrides.Clear(); fitKept.Clear(); ownWords.Clear(); wordings.Clear();
        audioTags = [];
        try { ResetScopeInputs(Editor.Project); }
        catch (ScopeRewritePlanException) { return false; }
        preparingRewriteAgain = true;
        wordingInputsCurrent = true;
        NewWords = string.Join(" ", Source.Where(word => word.Kind == WordKind.Word).Select(word => word.Text));
        RefreshReview();
        await SetInstructionAsync(instruction);
        if (Prepared is not null) return true;
        CancelRewriteAgainPreparation();
        return false;
    }

    internal void CancelRewriteAgainPreparation()
    {
        if (!preparingRewriteAgain || !IsOpen) return;
        preparingRewriteAgain = false;
        InvalidateProposal();
        Prepared = null;
        Estimate = null;
        wordingInputsCurrent = false;
        Changed?.Invoke(this, EventArgs.Empty);
    }
    /// <summary>The line the review shows while <see cref="TakeWindowsMoved"/> (Mac <c>followTakeWindows</c>' question): why Use waits,
    /// what stays and the way back. An undo that moves the windows back clears it.</summary>
    private string takeWindowsMovedLine = "";
    private void FollowTakeWindows(bool moved)
    {
        if (moved == TakeWindowsMoved) return;
        TakeWindowsMoved = moved;
        if (moved)
        {
            takeWindowsMovedLine = TakeWindowsMovedCopy();
            reviewProblem = takeWindowsMovedLine;
        }
        else
        {
            if (reviewProblem == takeWindowsMovedLine) reviewProblem = "";
            takeWindowsMovedLine = "";
        }
    }
    /// <summary>"The words beside these words changed after these takes were made, so they can't go in as they are. Your 2 paid takes
    /// are kept: undo the edit to use them."</summary>
    internal string TakeWindowsMovedCopy()
    {
        var beside = requestedScope is null ? "these words"
            : requestedScope.ClipId is { } id ? Editor.Clips.FirstOrDefault(clip => clip.Id == id) is { } row ? $"clip {row.Number}" : "this clip"
            : "the full take";
        var count = PaidTakeCount;
        var (kept, pronoun) = count switch
        {
            1 => ("Your paid take is kept", "it"),
            0 => ("Your paid takes are kept", "them"),
            _ => ($"Your {count} paid takes are kept", "them"),
        };
        return $"The words beside {beside} changed after these takes were made, so they can't go in as they are. {kept}: undo the edit to use {pronoun}.";
    }
    /// <summary>The review built for the project now places every included phrase where it was.</summary>
    private bool SameWindows()
    {
        try
        {
            var made = (generatedVoiceHunks.Length > 0 ? generatedVoiceHunks : PricedVoiceHunks)
                .Where((_, index) => generationWindows.ElementAtOrDefault(index) is not { LeftOut: true }).ToArray();
            if (made.Length == 0) return true;
            var fresh = RewriteReview.Build(this, prices, synthesisModel).VoiceHunks.Where(CanPriceHunk).ToArray();
            return made.All(phrase => fresh.Any(candidate => SameVoicePhrase(phrase, candidate)));
        }
        catch (VoiceLabWordDiffException) { return false; }
    }
    private void EditorPropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (Editor.IsLeaving || Editor.IsReadOnly) Dispose();
        else if (args.PropertyName == nameof(EditorViewModel.Busy)) Changed?.Invoke(this, EventArgs.Empty);
    }
    /// <summary>A change that only inserts words has no source words to replace (Mac, ADR-R42): the video has no time for them.</summary>
    internal const string InsertionCopy = "This adds words where you said nothing, and the video has no time for them, so it stays as recorded. Your edits are saved.";
    internal static string Refusal(Exception exception)
    {
        UiError.WriteFailure(exception, "Rewrite");
        return exception switch
        {
            VoiceLabGeometryException { Code: VoiceLabGeometryErrorCode.SeamFadeOutsideTake, TakeEdgeIsStart: bool start } =>
                $"This change is too close to the {(start ? "start" : "end")} of the take to blend in. Re-record this sentence instead.",
            VoiceLabGeometryException { Code: VoiceLabGeometryErrorCode.InsertionUnsupported } =>
                InsertionCopy,
            VoiceLabGeometryException { Code: VoiceLabGeometryErrorCode.RoomToneUnavailable } =>
                "This take has no half-second pause to copy the room sound from. Clean audio removes background sound from the whole take, so new words can blend in. Clean audio is not available in this build. Re-record this sentence instead.",
            VoiceLabGeometryException { Code: VoiceLabGeometryErrorCode.NoVoicedAudio } or
                VoiceLabAudioMathException { Code: VoiceLabAudioMathErrorCode.NoVoicedAudio } =>
                "There isn't enough timed speech to estimate this change. Your edits are saved.",
            RewriteGenerationException problem => problem.Message,
            VoiceLabSourceAudioException source => source.Message + " Your edits are saved.",
            VoiceLabGeometryException => "This change can't be placed in this take. Your edits are saved.",
            VoiceLabLengthBudgetException => "There isn't enough timed speech to estimate this change. Your edits are saved.",
            _ => UiError.Describe(exception, "Rewrite")
        };
    }

    public void Dispose()
    {
        if (!IsOpen) return;
        PersistSavedProposal();
        Changed -= SaveOnChanged;
        IsOpen = false;
        DisposeCore();
        Editor.SetRewriteRange(-1, -1);
        Editor.RewriteClosed(this);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void DisposeCore()
    {
        ResetThreads();
        StopReask();
        StopWordingFit();
        AutoFix.Reset();
        if (PhraseMicrophone is { } microphone) { microphone.Changed -= MicrophoneChanged; _ = microphone.DisposeAsync(); }
        Editor.SelectionChanged -= GenerationSelectionChanged;
        DisconnectVideoVoice();
        RetireGenerationWindows();
        InvalidateProposal();
        lifetime.Cancel();
        if (!dispatched) Interlocked.Exchange(ref proposalLease, null)?.Dispose();
        lifetime.Dispose();
        Editor.Changed -= EditorChanged;
        Editor.PropertyChanged -= EditorPropertyChanged;
    }
}

internal sealed class RewriteAnnouncements
{
    private bool proposing;
    private int proposalRevision;
    private string problem = "";

    internal IReadOnlyList<string> Next(bool busy, int revision, string refusal, string summary)
    {
        var messages = new List<string>();
        if (busy && !proposing) messages.Add("AI request in progress");
        if (revision != proposalRevision) messages.Add("New words ready: " + summary);
        if (refusal.Length > 0 && refusal != problem) messages.Add(refusal);
        proposing = busy;
        proposalRevision = revision;
        problem = refusal;
        return messages;
    }
}
