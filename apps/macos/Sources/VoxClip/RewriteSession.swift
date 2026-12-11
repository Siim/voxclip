import AppKit
import Observation
import VoxClipCore
import VoxClipMedia

/// Text Rewrite's entry rule (design.md §6.3.6 and §8, impl-plan V13): an editable project with AI and a scope, from the
/// menu, ⇧⌘R, the selection bar, the transcript's context menu and the clip bar alike. Voice Lab gates only Rewrite's voice
/// parts (phrases in your voice, making your voice, takes), and Insert Words, which waits for Core to place an insertion,
/// is never offered. Text Rewrite ships in Release (lead decision on item 26, V15); its voice parts stay behind the
/// Voice Lab setting and its beta notice (`AppModel.voiceLabRewriteEnabled`).
enum RewriteEntryPolicy {
    static func canRun(editable: Bool, scope: RewriteScope?) -> Bool { editable && scope != nil }
}

/// The chat version a tagged Rewrite session makes a take for (#114 S3).
struct RewriteVersionTake {
    let turnID: String
    let changeID: String
    let alternateID: String
    /// Binds the placed project to the version (`AgentTurns.bindAlternateTake`) and returns the project to show.
    let bind: @MainActor (_ placed: Project) throws -> Project
}

struct RewriteConnector {
    let connector: any LLMConnector
    let model: String
    let name: String
    let group: String
    let plan: String
}

@MainActor final class ConnectorConsentWait {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var operation: Task<Void, Never>?
    func confirm(_ consent: @escaping @MainActor () async -> Bool) async -> Bool {
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                operation = Task { [weak self] in
                    let approved = await consent()
                    self?.finish(approved)
                }
            }
        } onCancel: {
            Task { @MainActor [self] in
                operation?.cancel(); operation = nil; finish(false)
            }
        }
    }
    private func finish(_ approved: Bool) {
        let pending = continuation
        continuation = nil; operation = nil
        pending?.resume(returning: approved)
    }
}

/// One change of a proposal, in transcript order: C2's hunk for a clip or Full take (`ScopeRewriteDiff.Hunk`), or the
/// passage diff's for a selection, as the AI's reply made it. The reply becomes the transcript's proposal
/// (`EditorModel.proposal`), which the hunks (V14) and the change list (V15) review.
struct RewriteChange: Equatable, Sendable {
    var hunk: VoiceLabDiffHunk
    /// An insertion's place in a clip or Full take: the item it follows, nil before the scope's first item, for a change
    /// with source items, and for a selection's insertions.
    var insertionAfterItemID: String? = nil
    /// It adds something the speaker didn't say (voice-lab.md §8.1).
    var checkThis = false
    /// The `[a-b]` lines a clip or Full take edit comes from, with the AI's reason for each; empty for a selection.
    var lines: [String] = []
    var reasons: [String] = []
}

/// One Rewrite of a scope (design.md §6.3, impl-plan V13, plan M7): a clip, kept or suggested, Full take, or a word
/// selection. It runs as it opens, so the panel shows R1 at once: a clip or Full take goes through C1's `ScopeRewritePlan`
/// and `PatchRewriteService`, and its reply through C2's `ScopeRewriteDiff`; a selection through `VoiceRewriteService`
/// and the passage diff. Both end in `changes` and the task's `ChangeSet`. The session belongs to the tab it opened on.
@MainActor @Observable final class RewriteSession {
    var sendApproved = false
    /// Injectable system URL boundary; clicking recovery never launches a CLI or changes permissions.
    var openSettingsURL: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }
    var sendFailure: LLMError?
    #if DEBUG
    @ObservationIgnored var beforeFailurePresentation: @MainActor () async -> Void = {}
    #endif
    func waitForSend() async { _ = await sending?.value }
    let editor: EditorModel
    /// What the session rewrites (C1's `RewriteScope`).
    let rewriteScope: RewriteScope
    /// The project the session reads, scoped to its tab. An edit outside the scope moves it on (`follow`) and a run reads
    /// the editor's again; in R3 it keeps the proposal's, so an undo back to it shows the proposal again.
    private(set) var project: Project
    /// The take as the user reads it: corrections applied to words.
    private(set) var transcript: [TimedWord]
    var pricedAnyway: Set<Int> = []
    /// Voice changes the use-time guard settled in this Rewrite, by ordinal, with the stop (RewriteSettledPhrases.swift).
    var guardBlocked: [Int: String] = [:]
    var shorterFeedback: String?
    let wordingFit = RewriteWordingFitState()
    /// A next step's re-ask in flight, its AI suggestions and the advisory voice budget (RewriteNextSteps.swift).
    let reasking = RewriteReaskState()
    /// The automatic fixes of stuck phrases after an approved price (RewriteAutoFix.swift).
    let autoFix = RewriteAutoFixState()
    var calibratedTakeIDs: Set<UUID> = []
    /// The takes footer's Apply with every phrase kept as recorded: no take could be used, so nothing asks to discard.
    @ObservationIgnored var applyingTextFixesOnly = false
    private struct TextFixApplication {
        let proposalID: UUID
        let ordinals: Set<Int>
        let project: Project
        let finish: RewriteFinishUndo?
    }
    private var textFixApplication: TextFixApplication?
    /// The scope's items in order: the selection's, a clip's from its first to its last word, or the take's.
    private(set) var source: [TimedWord]
    /// Where voice changes are placed (`VoiceLabWindowPlanner`): the clip of a clip, or of a selection inside the tab's
    /// clip; else the take.
    let scope: VoiceLabOutputScope
    let envelope: AudioEnvelope?
    let connector: RewriteConnector?
    let prices: VoiceLabPriceCatalog?
    let synthesisModel: String?
    private(set) var isOpen = true
    private(set) var isProposing = false
    /// What the run asks, as the Ask field had it; empty asks Fix mistakes (`RewriteSuggestions.suggestion(for:)`).
    private(set) var instruction: String
    private(set) var problem = ""
    private(set) var readiness: ConnectorStatus?
    /// The proposal's changes, in transcript order; empty before a reply.
    private(set) var changes: [RewriteChange] = []
    private(set) var review: RewriteReview?
    private(set) var revision = 0
    private(set) var generation: RewriteGenerationSession?
    @ObservationIgnored var reserveChatPurchase: (@MainActor (Decimal) throws -> MakeItBudget.Purchase)?
    @ObservationIgnored var onChatPurchase: (@MainActor (String?, Decimal, Decimal) -> Void)?
    @ObservationIgnored var onChatPurchaseAsset: (@MainActor (String) -> Void)?
    /// Set when chat's Generate to hear opened this session for one version's words (#114 S3): Use Takes binds the placed
    /// take to that version instead of applying a separate edit.
    @ObservationIgnored var versionTake: RewriteVersionTake?
    @ObservationIgnored var onAutomaticTakeCharge: (@MainActor (Decimal) -> Void)?
    var takePlan: ClipTakePlan? {
        didSet {
            guard takePlan !== oldValue else { return }
            oldValue?.onPhraseInclusionChanged = nil
            takeWindowsMoved = false
            if takePlan != nil { paidWorkUsed = false }
            takePlan?.onPhraseInclusionChanged = { [weak self] in self?.recheckTakeInclusion() }
        }
    }
    /// Use put this Rewrite's paid work into the project (`acceptTakes`), so nothing paid is left to protect. A new plan
    /// starts again.
    var paidWorkUsed = false
    /// The proposal saved with its paid work before VoxClip quit or crashed, shown again with no AI call
    /// (`restoreSavedProposal`): its whole clip waits here until the card takes it (`restoreWholeClip`), and its paid
    /// patch takes are named until Make Takes adopts them from the journal.
    @ObservationIgnored var restoredProposal: RewriteSavedProposal?
    /// What `persistPaidWork` last wrote, so an unchanged proposal is not written again.
    @ObservationIgnored var savedProposalData: Data?
    @ObservationIgnored var draftProposalData: Data?
    /// How many of the restored proposal's paid patch takes the journal could give back when it was restored.
    @ObservationIgnored var restoredTakesKept = 0
    /// The last `savedProposalInputs` and the project it was made from.
    @ObservationIgnored var savedInputsDigest: (project: Project, digest: String)?
    /// An edit outside the scope moved the windows the plan's paid takes were made for (`move`): the plan and its takes
    /// stay, but it is not current until an undo moves the windows back or the takes are discarded (`discardPaidTakes`).
    var takeWindowsMoved = false
    /// The review the take plan was made from, which `move` compares a rebuilt review with.
    @ObservationIgnored var takePlanReview: RewriteReview?
    /// What the take plan was made from, which its currency compares and a stale stop names (`staleCause`).
    @ObservationIgnored var takePlanBasis: TakePlanBasis?
    /// "How should it sound?" (ADR-R46): the whole-clip revoice's card and run, and its take plan over the script's parts.
    var wholeClip: WholeClipRevoiceSession?
    @ObservationIgnored var wholeClipPlan: ClipTakePlan?
    @ObservationIgnored var wholeClipPlanScript: WholeClipScript?
    @ObservationIgnored var wholeClipPlanSettled = false
    @ObservationIgnored var wholeClipUsedPlanIdentity: VoiceTakeIdentity?
    var voicePanelAsEdited = false
    var retiredWholeClipVoiceSpend: Decimal = 0
    var speechContextOffer: RewriteSpeechContextReview?
    private var requestedSurroundingSentenceOrdinal: Int?
    var surroundingSentenceOrdinal: Int? {
        get {
            guard let ordinal = requestedSurroundingSentenceOrdinal else { return nil }
            guard reviewedVoiceOrdinals.contains(ordinal) else {
                requestedSurroundingSentenceOrdinal = nil
                return nil
            }
            return ordinal
        }
        set { requestedSurroundingSentenceOrdinal = newValue }
    }
    var speechContextReview: RewriteSpeechContextReview?
    var acceptedSpeechContext: RewriteSpeechContextReview?
    var speechContextProblem = ""
    /// The phrases a refused surrounding sentence was for: their next steps show with `speechContextProblem`.
    var speechContextRefusedOrdinals: [Int] = []
    /// Why the last takes plan could not be made or used (`ClipTakePlan.Failure` and the rest): its next steps, and the
    /// footer's blocker, show until the inputs change or a fresh plan is made.
    var takePlanFailure: (any Error)?
    #if DEBUG
    /// Passed to every take plan this session makes (`ClipTakePlan.publishOverride`).
    @ObservationIgnored var publishOverride: ((Int, VoiceLabPublishedTake) -> VoiceLabPublishedTake)?
    #endif
    var takeQuotePhrase: Int?
    let wordCheckFailures = RewriteWordCheckFailures()
    var focusedTakePhrase = 0
    var takeRowsShown = true
    /// The phrase whose My words field shows: one free-text field at a time (PhraseOwnWords.swift).
    var ownWordsEditing: Int?
    let ownWordsAdvice = OwnWordsAdvice()
    /// Say it myself's recorder, one phrase at a time (MicrophoneTake.swift).
    let phraseMicrophone = PhraseMicrophoneTake()
    @ObservationIgnored var takeStorage: VoiceLabTakeStorage?
    @ObservationIgnored var takeBackend: ((Int, @escaping VoiceLabTakeDispatchBoundary) -> ClipTakePlan.Backend)?
    @ObservationIgnored var takePlanOrdinals: [Int] = []
    @ObservationIgnored var takeRegion: ElevenLabsRegion?
    /// Takes whose match against the speech beside them was measured (voice-lab §6.13).
    @ObservationIgnored var videoVoiceMeasured: Set<UUID> = []
    /// The Director task the Rewrite job shows (impl-plan V12m); the session drives it.
    let task: DirectorTask
    /// The AIs R0 lists, once detected.
    var choices: [ConnectorChoice] = []
    /// The work a panel action started (detection, a run, Try Again); closing the session cancels it.
    @ObservationIgnored var actionTask: Task<Void, Never>?
    func configureGeneration(client: ElevenLabsVoiceLab, store: VoiceConsentStore, speaker: VoiceSpeakerCheck) {
        takePlan?.invalidate(); takePlan = nil
        generation?.invalidate()
        let region = client.region
        takeRegion = region
        let model: EditorModel = editor
        let dataRoot: URL = model.app.locations.root
        let paidRoot: URL = dataRoot.appendingPathComponent("VoiceLab", isDirectory: true)
        let scratchRoot: URL = dataRoot.appendingPathComponent("VoiceLabScratch", isDirectory: true)
        let storage = VoiceLabTakeStorage(projectId: model.project.id,
            paidRoot: paidRoot, scratchRoot: scratchRoot)
        takeStorage = storage
        if phraseMicrophone.transcriber == nil {
            let engine = model.project.transcript?.engine
            let whisper = engine?.id == .whispercpp ? engine?.modelId.flatMap { id in model.app.shared.map { (BundledModelCatalog(shared: $0), id) } } : nil
            phraseMicrophone.transcriber = OnDeviceTakeTranscriber(locations: model.app.locations, whisper: whisper)
        }
        // §8.5 timing recovery's free fallback: an on-device transcriber already installed, never a download.
        let localTiming = VoiceLabLocalTimingSource.onDevice(locations: model.app.locations,
            scratch: scratchRoot.appendingPathComponent("timing", isDirectory: true))
        let run = VoiceLabTakeRun(client: client, store: store, speaker: speaker, storage: storage, dispatchIfCurrent: { [weak self] _, start in
            guard let generation = await self?.generation else { throw VoiceLabError.consentRequired }
            try await generation.dispatchWithCurrentCost(start)
        }, localTiming: localTiming) { [weak self] in
            await self?.generationIsCurrent(region: region) ?? false
        }
        generation = RewriteGenerationSession(run: run) { [weak self] in self?.generationIsCurrent(region: region) ?? false }
        generation?.fixedModelID = VoiceLabWordingFit.modelID
        // The voice Rewrite starts with, when listed: this video's own (voice-lab §6.13), else the anchor, Settings ›
        // Voices' "Use the new voice for Rewrite" first (§6.12).
        wireInitialVoice()
        generation?.onFailure = { [weak self] error in self?.logFailure(error, stage: "generation") }
        generation?.prepareDurationRender = durationRenderPreparer()
        takeBackend = { [weak self] count, dispatch in
            let runs = (0..<count).map { _ in
                VoiceLabTakeRun(client: client, store: store, speaker: speaker, storage: storage, dispatchIfCurrent: dispatch,
                                 localTiming: localTiming, acceptedCharge: { [weak self] amount in
                                     await self?.reportAutomaticTakeCharge(amount)
                                 }) { [weak self] in
                    await self?.generationIsCurrent(region: region) ?? false
                }
            }
            return ClipTakePlan.Backend(runs: runs)
        }
        includedVoicesSeen = includedVoice
        generation?.validatePlacement = { [weak self] window in
            guard let self else { throw CancellationError() }
            try self.editor.validateVoiceLabPlacement(window, localCommands: self.localCommands)
        }
        generation?.prepareQuote = { [weak self] in await self?.prepareTakes() }
        // A plan holding paid work stays when the inputs change: it is stale while they differ, and its takes go only on
        // the user's Discard Takes (voice-lab.md "What counts as an edit").
        generation?.onInputsChanged = { [weak self] in
            guard let self, !hasPaidPatchWork else { return }
            takePlan?.invalidate()
        }
        generation?.readMonthlyCap = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.currentGenerationCap()
        }
    }
    /// Why finding the voices failed before a generation exists, R2's callout; nil clears it as Make Takes tries again.
    func reportGenerationProblem(_ error: (any Error)?) { problem = error.map { reported($0, stage: "voices") } ?? "" }
    /// Takes need Voice Lab's Rewrite on, its ElevenLabs consent and region, and a session that is current.
    func generationIsCurrent(region: ElevenLabsRegion) -> Bool {
        voiceSpendCurrent && !isProposing && !wordingIsLocked && !isReasking && editor.app.voiceLabRewriteEnabled && editor.app.bool("voiceLab.providerConsent.elevenlabs") &&
            editor.app.string("transcription.elevenlabs.region", fallback: "default") == region.rawValue
    }
    /// Prepares and sends a selection's quotes; tests move its clock past a quote's 300 s window.
    @ObservationIgnored let passageService: VoiceRewriteService?
    /// Prepares and sends a clip's or Full take's quotes.
    @ObservationIgnored let scopeService: PatchRewriteService?
    @ObservationIgnored private let connectorIsCurrent: @MainActor () -> Bool
    @ObservationIgnored private let consent: @MainActor () async -> Bool
    /// The run in flight; `close` and an edit in the scope cancel it.
    @ObservationIgnored private(set) var sending: Task<Bool, Never>?
    /// R3: what an edit in the scope set aside, the transcript's proposal and the panel as it showed it. An undo back to
    /// `project` shows both again, with every review.
    struct SetAside {
        let proposal: TranscriptProposal?
        let shown: DirectorTask.Shown
        let takePlanInputs: (commands: [EditCommand], ordinals: [Int])?
    }
    @ObservationIgnored private(set) var setAside: SetAside?
    @ObservationIgnored var setAsideDraft: RewriteSavedProposal?
    @ObservationIgnored var restoringDraftScope: String?
    @ObservationIgnored private weak var wholeFinishUndo: RewriteFinishUndo?
    @ObservationIgnored var draftInstruction: String?
    @ObservationIgnored var draftPartialUseRemainingPhrases: Int?
    /// The transcript proposal this session made from the reply (`EditorModel.proposal`), which its change list reviews.
    @ObservationIgnored private(set) var proposalID: UUID?
    /// Each change's parts as the reply made them; a change whose parts differ was edited in the popover.
    @ObservationIgnored private(set) var replyParts: [Int: [TranscriptChange.Part]] = [:]
    /// The voice changes left out because they can't be made now (`voiceUnavailable`): Voice Lab's Turn on, or a review
    /// that places them, includes them again (design.md R2).
    @ObservationIgnored var leftOutUnavailable: Set<Int> = []
    @ObservationIgnored var includedVoicesSeen: [Int] = []
    /// What a run replaced, shown again when the run ends with nothing sent or proposed: a declined sheet, a send gone
    /// stale. Nil for a session's first run, which closes instead, as Stop does.
    @ObservationIgnored private var replaced: Replaced?
    /// A task's panel and the session's proposal as a run found them.
    struct Replaced {
        let shown: DirectorTask.Shown
        let changes: [RewriteChange]
        let review: RewriteReview?
        let setAside: SetAside?
        let proposal: TranscriptProposal?
        let proposalID: UUID?
        let replyParts: [Int: [TranscriptChange.Part]]
        let leftOutUnavailable: Set<Int>
    }
    /// Counts R2's observations: the change list follows the transcript's reviews, Voice Lab and the takes
    /// (`showProposal`), and only the latest observation shows it again.
    @ObservationIgnored var proposalObservation = 0
    /// Voice Lab's work a footer started (finding voices, Use Take); closing the session cancels it.
    @ObservationIgnored var takesTask: Task<Void, Never>?
    private(set) var finishingTakeAcceptance = false
    /// The session applies its own changes (Apply, Use Takes): the edit that follows is not an edit in its scope. Set only
    /// around the synchronous edit (`ownEdit`), so an edit the user makes while takes publish is still followed.
    @ObservationIgnored private var applying = false
    /// The scope before and after Rewrite's last own whole-clip commit (`commitOwnEdit`): the editor's Undo back to `before`
    /// and Redo back to `after` are the card's own (`followOwnCommit`).
    struct OwnCommit {
        let before: Project
        let after: Project
    }
    @ObservationIgnored private var ownCommit: OwnCommit?
    /// The review being built again, off the main actor, after an edit outside the scope moved the session on (`move`).
    /// Make Takes and Use Takes wait for it.
    @ObservationIgnored private(set) var reviewing: Task<Void, Never>?

    init(editor: EditorModel, scope rewriteScope: RewriteScope, instruction: String = "", envelope: AudioEnvelope?, connector: RewriteConnector?,
         prices: VoiceLabPriceCatalog? = nil, synthesisModel: String? = nil, forClipID: String? = nil,
         consent: @escaping @MainActor () async -> Bool = { false }, connectorIsCurrent: @escaping @MainActor () -> Bool = { true }) {
        let project = forClipID.map { editor.project.scoped(to: $0) } ?? editor.project
        self.editor = editor; self.rewriteScope = rewriteScope; self.project = project
        self.instruction = instruction
        let corrected = Self.corrected(project)
        let items = Self.items(of: rewriteScope, in: corrected, project: project)
        transcript = corrected
        source = items
        scope = Self.outputScope(of: rewriteScope, in: project)
        self.envelope = envelope; self.connector = connector; self.prices = prices; self.synthesisModel = VoiceLabWordingFit.modelID
        self.consent = consent; self.connectorIsCurrent = connectorIsCurrent
        passageService = editor.app.shared.map(VoiceRewriteService.init)
        scopeService = editor.app.shared.map(PatchRewriteService.init)
        let words = Self.scopeWords(rewriteScope, source: items, project: project, editor: editor)
        task = DirectorTask(scope: rewriteScope, words: words, state: connector == nil ? .choosingAI : .running,
                            close: PanelAction(id: "close", title: "Close Rewrite") { [weak editor] in editor?.closeRewrite() })
        if connector == nil { task.show(.choosingAI, headline: PanelHeadline(text: "Who should rewrite \(words.name)?"), cards: [.text("Checking which AIs are set up…")]) }
        refreshContext()
        // As the panel appears, the AI's status for the context line's dot (design.md §6.3.4).
        task.appeared = { [weak self] in await self?.detectConnector() }
    }

    // MARK: The scope's words

    /// The take with corrections applied to words.
    static func corrected(_ project: Project) -> [TimedWord] {
        (project.transcript?.words ?? []).map { word in
            var corrected = word
            if word.kind == .word { corrected.text = project.edits.corrections[word.id] ?? word.text }
            return corrected
        }
    }
    /// The positions a clip spans in the take, nil for an unknown clip.
    static func clipRange(_ id: String, in project: Project) -> ClosedRange<Int>? {
        let words = project.transcript?.words ?? []
        guard let clip = project.edits.clips.first(where: { $0.id == id }),
              let lower = words.firstIndex(where: { $0.id == clip.startWordId }),
              let upper = words.firstIndex(where: { $0.id == clip.endWordId }), lower <= upper else { return nil }
        return lower...upper
    }
    /// The tab's clip when a selection lies inside it.
    static func enclosingClip(_ range: ClosedRange<Int>, in project: Project) -> String? {
        guard let id = project.edits.activeClipId, let clip = clipRange(id, in: project),
              clip.contains(range.lowerBound), clip.contains(range.upperBound) else { return nil }
        return id
    }
    static func items(of scope: RewriteScope, in transcript: [TimedWord], project: Project) -> [TimedWord] {
        guard !transcript.isEmpty else { return [] }
        switch scope {
        case .fullTake: return transcript
        case .clip(let id): return clipRange(id, in: project).map { Array(transcript[$0]) } ?? []
        case .selection(let range):
            let lower = max(0, range.lowerBound), upper = min(transcript.count - 1, range.upperBound)
            return lower <= upper ? Array(transcript[lower...upper]) : []
        }
    }
    static func outputScope(of scope: RewriteScope, in project: Project) -> VoiceLabOutputScope {
        switch scope {
        case .fullTake: return .full
        case .clip(let id): return .clip(id)
        case .selection(let range): return enclosingClip(range, in: project).map(VoiceLabOutputScope.clip) ?? .full
        }
    }
    /// The scope in its copy's words (design.md §6.3 "Scope words"): a selection counts its words; a clip and Full take
    /// count their kept words, which are what the AI reads.
    static func scopeWords(_ scope: RewriteScope, source: [TimedWord], project: Project, editor: EditorModel) -> DirectorScope {
        switch scope {
        case .selection(let range):
            return DirectorScope(kind: .selection(inClip: enclosingClip(range, in: project) != nil), wordCount: source.filter { $0.kind == .word }.count)
        case .clip(let id):
            let cut = Set(project.edits.cutWordIds)
            return DirectorScope(kind: .clip(number: editor.clipNumber(id) ?? 1), wordCount: source.filter { $0.kind == .word && !cut.contains($0.id) }.count)
        case .fullTake:
            let cut = Set(project.edits.cutWordIds)
            return DirectorScope(kind: .fullTake, wordCount: source.filter { $0.kind == .word && !cut.contains($0.id) }.count)
        }
    }
    /// R1's "{m:ss}" for the scope: a clip's and Full take's edited length, a selection's span.
    var span: Double {
        switch rewriteScope {
        case .selection: return (source.last?.end ?? 0) - (source.first?.start ?? 0)
        case .clip(let id): return editor.editedDuration(project.edits.clips.first { $0.id == id })
        case .fullTake: return editor.editedDuration(nil)
        }
    }
    /// Reads the scope again from the editor's project, as a new run does.
    private func reread() {
        project = editor.project.scoped(to: project.edits.activeClipId)
        derive()
    }
    private func derive() {
        transcript = Self.corrected(project)
        source = Self.items(of: rewriteScope, in: transcript, project: project)
        task.rescope(Self.scopeWords(rewriteScope, source: source, project: project, editor: editor))
    }

    // MARK: Running

    private var canUseEditorProject: Bool { isOpen && !editor.transcription.isRunning && editor.capabilities.edit }
    /// The wording inputs and AI connector still match (impl-plan §3.3).
    var current: Bool { canUseEditorProject && inside(editor.project) == inside(project) && connectorIsCurrent() }
    /// Voice work depends on the scoped voice identity, not the wording inputs or the AI connector.
    var voiceSpendCurrent: Bool {
        guard canUseEditorProject else { return false }
        let edited = editor.project
        return edited == project || voiceIdentity(edited) == voiceIdentity(project)
    }
    /// "Rewrite", or "Rewrite…" when the send asks first (design §6.3.1): an API key, or a CLI signed in with one.
    var proposalButton: String { sendAsksFirst ? "Rewrite…" : "Rewrite" }
    /// The note beside the button that sends (design.md R1's footer); empty while no AI is chosen (R0).
    var sendLine: String {
        guard let connector else { return "" }
        let words = task.words.words
        switch connector.group {
        case "apiKey": return "Sends \(words) to \(connector.name) with your key."
        case "cli":
            switch editor.app.cliSignIn(connector.connector.id) {
            case .plan: return "Sends \(words) to \(connector.name) with your sign-in. Counts toward your \(connector.plan)."
            case .apiKey: return "Sends \(words) to \(connector.name), billed to the API key it is signed in with."
            case nil: return "Sends \(words) to \(connector.name) with your sign-in."
            }
        default:
            if connector.connector.id.rawValue == "apple-foundation" { return "Runs on this Mac. Nothing leaves it." }
            let id = connector.connector.id.rawValue
            let fallback = editor.app.providers.first(where: { $0.id == id })?.baseUrl ?? ""
            return Self.localSendLine(words: words, baseURL: editor.app.string("llm.baseUrl.\(id)", fallback: fallback))
        }
    }
    /// A local server's send line: on this Mac, or "Sends {the scope's words} to {host}." (design.md R1's footer).
    static func localSendLine(words: String, baseURL: String) -> String {
        guard let host = URL(string: baseURL)?.host?.lowercased() else { return "Sends \(words) to the configured server." }
        if host == "localhost" || host == "::1" || host == "[::1]" || host.split(separator: ".").count == 4 && host.hasPrefix("127.") {
            return "Runs on this Mac. Nothing leaves it."
        }
        return "Sends \(words) to \(host)."
    }
    /// The AI's status now, for the context line's dot, which keeps an answer's "answered in {t} s".
    func detectConnector() async {
        guard current, let connector else { return }
        let result: ConnectorStatus?
        if let provider = editor.app.providers.first(where: { $0.id == connector.connector.id.rawValue }) {
            result = await editor.app.connectorStatus(provider, using: connector.connector)
        } else { result = await connector.connector.status() }
        guard !Task.isCancelled, current else { return }
        readiness = result
        if case .answered(let seconds) = task.context?.state { refreshContext(answered: seconds) } else { refreshContext() }
    }

    /// Starts the run as the session opens: R1 at once, or R0's detection when no AI is chosen.
    func start() {
        guard isOpen else { return }
        actionTask?.cancel()
        // Paid work saved before VoxClip quit or crashed comes back first, with its proposal and no AI call.
        if restoreSavedProposal() { return }
        if connector == nil {
            if stopForUsedRevoice() { return }
            actionTask = Task { [weak self] in await self?.showChooser() }
        } else if let work = begin() {
            actionTask = Task { _ = await work.value }
        }
    }
    func startVoicePanel(whole: Bool) {
        voicePanelAsEdited = true
        task.appeared = nil
        if !restoreSavedProposal() { showProposal() }
        selectWholeClipMode(whole)
    }

    /// Runs Rewrite on the scope again, asking `instruction` when given (the Ask field's text): Rewrite Again, Try Again
    /// and a new Rewrite of the same scope. False when nothing was proposed.
    @discardableResult func run(instruction next: String? = nil, feedback: String? = nil) async -> Bool {
        guard isOpen else { return false }
        if let next { instruction = next }
        shorterFeedback = feedback
        guard connectorIsCurrent() else {
            editor.restartRewrite(self)
            return false
        }
        guard connector != nil else {
            reread()
            if !stopForUsedRevoice() { await showChooser() }
            return false
        }
        guard let work = begin() else { return false }
        return await work.value
    }
    /// The run's first part, before any wait, so the panel never draws a state before R1: the project's AI lease, the scope
    /// read again, R1 with nothing sent, then the send in `sending`. Nil while another AI request holds the project.
    private func begin() -> Task<Bool, Never>? {
        guard isOpen, !isProposing, let connector else { return nil }
        stopWordingFit(refresh: false)
        guard let lease = editor.llmRuns.acquire() else {
            let busy = editor.finding ? "Find Clips is still running. Choose Try Again when it finishes."
                                      : "Another AI request on this project is still running. Choose Try Again when it finishes."
            if case .error(let error) = task.state { fail(error, problem: busy) } else { fail(.message(busy)) }
            return nil
        }
        let runs = editor.llmRuns
        // A new run replaces this Rewrite's own saved proposal (closing over paid work asked first); the journal keeps its
        // takes. A record this Rewrite neither restored nor wrote (its scope read differently when it opened) stays for an
        // Undo that makes it match again, or until its 60 days are up.
        if restoredProposal != nil || savedProposalData != nil { forgetSavedProposal() }
        replaced = hasRun ? Replaced(shown: task.shown, changes: changes, review: review, setAside: setAside, proposal: ownProposal,
                                     proposalID: proposalID, replyParts: replyParts, leftOutUnavailable: leftOutUnavailable) : nil
        hasRun = true
        invalidate()
        reread()
        changes = []; review = nil; setAside = nil; problem = ""
        clearProposal()
        if stopForUsedRevoice() { runs.release(lease); return nil }
        isProposing = true
        let expected = revision
        beginRun()
        let started = ContinuousClock.now
        let work = Task { [self] () -> Bool in
            let proposed = await send(connector, expected: expected, started: started)
            runs.release(lease)
            isProposing = false
            // Declining consent restores the previous view; stale successful replies show R3 instead.
            if isOpen, task.state == .running { restoreReplaced() }
            if !proposed, isOpen, task.state == .changed, case .changed? = replaced?.shown.state,
               let draft = setAsideDraft ?? RewriteSavedProposalStore.load(draftProposalURL),
               draft.projectId == project.id, draft.scope == savedProposalScope,
               restoreMatchingSetAsideDraft(draft, in: editor.project.scoped(to: project.edits.activeClipId)) {
                replaced = nil
            }
            if proposed { await beginAutomaticWordingFit() }
            return proposed
        }
        sending = work
        return work
    }
    /// What a run sends: a selection's passage request, or a clip's or Full take's plan, each with its quote.
    enum PreparedSend {
        case passage(VoiceRewriteRequest, VoiceRewriteQuote, VoiceRewriteService)
        case scope(ScopeRewritePlan, PatchRewriteQuote, PatchRewriteService)
    }
    /// The run after R1 shows: the request and its quote, made fresh for every send (a quote binds the connector, the model
    /// and the prompt, and the services refuse one older than 300 s); the route (`consent`: the one-time privacy consent,
    /// then the cost sheet on a key); the send; and the reply as changes. Nothing is sent or announced until the route
    /// passes.
    private func send(_ connector: RewriteConnector, expected: Int, started: ContinuousClock.Instant) async -> Bool {
        do {
            let prepared = try await prepareSend(connector)
            guard !Task.isCancelled, current, revision == expected else { return false }
            guard await ConnectorConsentWait().confirm(consent) else { return false }
            guard !Task.isCancelled, current, revision == expected else { return false }
            sendRun()
            guard let (checked, nextActions) = try await reply(prepared, connector: connector, accept: { [self] in
                guard acceptReply(expected: expected) else { return false }
                advanceRun(to: 3)
                return true
            }) else { return false }
            guard acceptReply(expected: expected) else { return false }
            draftInstruction = nil
            draftPartialUseRemainingPhrases = nil
            if !current {
                guard case .success = checked.review, !checked.changes.isEmpty else { return false }
                setAsideDraft = persistDraft(checked.changes)
                return false
            }
            setAsideDraft = nil
            skipDraftOnClose = false
            receive(checked)
            reasking.suggestions = nextActions
            let elapsed = started.duration(to: .now).components
            finishRun(seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            if let proposal = ownProposal { persistDraft(changes, proposal: proposal) }
            return true
        } catch VoiceLabWordDiffError.tokenLimit {
            // A reply too long to review shows its problem (R1x).
            guard isOpen, revision == expected, task.state != .changed else { return false }
            fail(.message(VoiceLabPatchBudget.disabledCopy))
            return false
        } catch {
            guard isOpen, revision == expected, task.state != .changed else { return false }
            await fail(error is CancellationError ? LLMError.cancelled : error, expected: expected)
            return false
        }
    }
    /// The reply to `prepared` as changes with their review, and its AI-suggested next steps; nil when `accept`, asked as
    /// the reply arrives and before it is checked, refuses it.
    func reply(_ prepared: PreparedSend, connector: RewriteConnector,
               accept: @MainActor () -> Bool) async throws -> (Checked, [RewriteNextAction])? {
        switch prepared {
        case .passage(let input, let quote, let service):
            let result = try await service.propose(input, connector: connector.connector, model: connector.model,
                authorization: VoiceRewriteAuthorization(quote: quote, approved: true))
            guard accept() else { return nil }
            let source = source, text = result.proposedText, audioTags = result.audioTags
            return (try await check { try VoiceLabWordDiff.diff(source: source, newText: text, audioTags: audioTags).hunks.map { RewriteChange(hunk: $0) } },
                    result.nextActions)
        case .scope(let plan, let quote, let service):
            let result = try await service.propose(plan.request, connector: connector.connector, model: connector.model,
                authorization: PatchRewriteAuthorization(quote: quote, approved: true))
            guard accept() else { return nil }
            return (try await check {
                try ScopeRewriteDiff.hunks(plan: plan, proposal: result).map {
                    RewriteChange(hunk: $0.hunk, insertionAfterItemID: $0.insertionAfterItemID, checkThis: $0.checkThis, lines: $0.lines, reasons: $0.reasons)
                }
            }, result.nextActions)
        }
    }
    private func acceptReply(expected: Int) -> Bool {
        guard isOpen, revision == expected else { return false }
        guard !Task.isCancelled, connectorIsCurrent(), current || task.state == .changed else {
            clearProposal()
            showChanged(reason: connectorIsCurrent() ? .scope : .ai)
            return false
        }
        return true
    }
    /// The request a run sends, made off the main actor: placing a selection and planning a clip or Full take read the
    /// whole take (impl-plan §3.1). The quote is the service's.
    func prepareSend(_ connector: RewriteConnector, feedback: String? = nil) async throws -> PreparedSend {
        let project = wholeClipReplacement?.removing(from: project) ?? project
        let rewriteScope = rewriteScope, envelope = envelope
        let language = project.transcript?.language ?? "en"
        let asked = RewriteSuggestions.suggestion(for: instruction).instruction
        let feedback = feedback ?? shorterFeedback
        switch rewriteScope {
        case .selection:
            guard let service = passageService else { throw VoxClipError.sharedResourcesMissing }
            let source = source, transcript = transcript, scope = scope
            let range = try await offMain {
                try Self.passageRange(project: project, scope: scope, envelope: envelope, source: source, transcript: transcript)
            }
            var input = VoiceRewriteRequest(id: UUID(), scope: .passage, sourceWords: source.filter { $0.kind == .word }, instruction: asked,
                language: language, targetSeconds: range.targetSeconds, minChars: range.minChars, maxChars: range.maxChars, feedback: feedback)
            input.slots = Self.rewriteSlots(source: source, transcript: transcript, samples: rateSamples(VoiceLabWordingFit.modelID),
                                            spread: rateSpread(VoiceLabWordingFit.modelID))
            return .passage(input, try await service.prepare(input, connector: connector.connector.id, model: connector.model), service)
        case .clip, .fullTake:
            guard let service = scopeService else { throw VoxClipError.sharedResourcesMissing }
            let plan = try await offMain {
                try ScopeRewritePlan.make(project: project, scope: rewriteScope, instruction: asked, language: language, envelope: envelope, feedback: feedback)
            }
            return .scope(plan, try await service.prepare(plan.request, connector: connector.connector.id, model: connector.model), service)
        }
    }
    /// Each span's time in the video and its word budget (ai.md §12.9), at the speaker's pace and the measured take lengths:
    /// the voice's calibration, then this project's (`rateSamples`, `rateSpread`). Nil when the transcript has no speaking
    /// rate: the length line alone goes.
    nonisolated static func rewriteSlots(source: [TimedWord], transcript: [TimedWord], samples: [VoiceLabRateSample],
                                         spread: Double) -> [VoiceRewriteSlot]? {
        guard let wordsPerSecond = try? VoiceRewriteSlots.wordsPerSecond(transcript: transcript) else { return nil }
        return try? VoiceRewriteSlots.make(sourceWords: source, wordsPerSecond: wordsPerSecond, multiplier: VoiceLabWordingFit.multiplier(samples),
                                           spread: spread)
    }
    /// A selection's length range (voice-lab.md §8.9.1): its words placed as one window, or, as C1 does for a line, the
    /// span of its items when there is no envelope or the window is refused. Text Rewrite never needs the placement, which
    /// only voice changes do (`RewriteReview`); a refusal saying the scope does not render as it stands stays the run's.
    nonisolated static func passageRange(project: Project, scope: VoiceLabOutputScope, envelope: AudioEnvelope?, source: [TimedWord],
                                         transcript: [TimedWord]) throws -> VoiceLabLengthRange {
        let rate = try VoiceLabLengthBudget.rate(transcript: transcript).charactersPerSecond
        if let envelope, let first = source.first(where: { $0.kind == .word }), let last = source.last(where: { $0.kind == .word }) {
            do {
                let window = try VoiceLabWindowPlanner.place(project: project, scope: scope, envelope: envelope, firstWordId: first.id, lastWordId: last.id)
                let silence = try VoiceLabWindowPlanner.lendableSilence(project: project, scope: scope, window: window)
                return try VoiceLabLengthBudget.passage(window: window, transcript: transcript, incomingSilence: silence.incoming,
                                                        outgoingSilence: silence.outgoing, rate: rate)
            } catch let refusal as VoiceLabGeometryError {
                if case .invalidInput(let segmentId) = refusal, segmentId != nil { throw refusal }
            } catch {}
        }
        return try VoiceLabLengthBudget.fullTake(transcript: source, rate: rate)
    }
    /// Runs Core's pure work off the main actor: a long take's plan or review never holds up R1 or an edit (§3.1).
    private func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        #if DEBUG
        let probe = editor.rewriteWorkProbe
        #else
        let probe: (@Sendable (Bool) -> Void)? = nil
        #endif
        return try await Task.detached(priority: .userInitiated) {
            probe?(pthread_main_np() != 0)
            return try work()
        }.value
    }
    /// A reply's changes with their review, or why the review was refused.
    typealias Checked = (changes: [RewriteChange], review: Result<RewriteReview, any Error>)
    /// R1's "Check that each change fits", off the main actor: the reply's diff, then the review of its voice changes.
    private func check(_ diff: @escaping @Sendable () throws -> [RewriteChange]) async throws -> Checked {
        let inputs = reviewInputs
        return try await offMain {
            let found = try diff()
            return (found, Result { try RewriteReview.build(found.map(\.hunk), inputs) })
        }
    }
    /// What the review reads now.
    var reviewInputs: RewriteReview.Inputs {
        reviewInputs(for: project, transcript: transcript)
    }
    private func reviewInputs(for project: Project, transcript: [TimedWord]) -> RewriteReview.Inputs {
        RewriteReview.Inputs(transcript: transcript, project: wholeClipReplacement?.removing(from: project) ?? project,
            scope: scope, envelope: envelope, prices: prices, synthesisModel: synthesisModel,
            voiceCalibration: voiceCalibration)
    }
    private func receive(_ checked: Checked) {
        stopWordingFit(refresh: false)
        wordingFit.round = 0; wordingFit.completed = false; wordingFit.stopped = false
        wordingFit.initialEstimates = [:]; wordingFit.frozen = []; wordingFit.kept = []; wordingFit.problem = ""
        wordingFit.measured = nil
        pricedAnyway = []
        guardBlocked = [:]
        takePlanFailure = nil
        reasking.reset()
        autoFix.reset()
        changes = checked.changes
        switch checked.review {
        case .success(let built): review = built
        case .failure(let error): review = nil; problem = reported(error, stage: "review")
        }
    }
    /// The reply's changes and their review, on the main actor: how the DEBUG scenes and tests show a proposal.
    func receive(_ found: [RewriteChange]) {
        let inputs = reviewInputs
        receive((found, Result { try RewriteReview.build(found.map(\.hunk), inputs) }))
    }
    /// The proposal saved with this scope's unused paid work (`RewriteSavedProposal`) when its scope reads as it did then:
    /// its changes, inclusions and kept wordings as they were, with no AI call and nothing paid. Its whole clip comes back
    /// on the card (`restoreWholeClip`), and its patch takes when Make Takes adopts them from the journal. False when
    /// nothing was saved for these inputs.
    @discardableResult func restoreSavedProposal(draftScope: String? = nil) -> Bool {
        guard isOpen, !hasRun, let inputs = savedProposalInputs else { return false }
        let draftKey = draftScope ?? savedProposalScope
        if draftKey == savedProposalScope, let saved = RewriteSavedProposalStore.load(savedProposalURL),
           saved.projectId == project.id, saved.scope == savedProposalScope, saved.inputs == inputs,
           !saved.changes.isEmpty || saved.wholeClip != nil, restore(saved, paid: true) { return true }
        let draftURL = RewriteSavedProposalStore.url(paidRoot: editor.rewritePaidRoot, projectId: project.id, scope: draftKey, draft: true)
        guard let draft = RewriteSavedProposalStore.load(draftURL),
              draft.projectId == project.id, draft.scope == draftKey, !draft.changes.isEmpty || draft.wholeClip != nil else { return false }
        if draftKey == savedProposalScope, draft.inputs == inputs { return restoreDraft(draft) }
        setAsideDraft = draft
        showChanged()
        return true
    }

    func restoreDraft(_ draft: RewriteSavedProposal, announce: Bool = true) -> Bool {
        guard isOpen, !hasRun, draft.projectId == project.id, draft.scope == savedProposalScope,
              draft.inputs == savedProposalInputs else { return false }
        if draft.wholeClip != nil, draft.changes.isEmpty { voicePanelAsEdited = true; task.appeared = nil }
        guard restore(draft, paid: draft.patchTakes > 0 || draft.wholeClip != nil, announce: announce) else { return false }
        if draft.wholeClip != nil { selectWholeClipMode(true) }
        return true
    }

    private func restore(_ saved: RewriteSavedProposal, paid: Bool, announce: Bool = true) -> Bool {
        let found = saved.changes.map(\.change)
        receive(found)
        guard review != nil else { changes = []; problem = ""; return false }
        hasRun = true
        // What the creator asked this time waits for Rewrite Again when it is neither the default nor what the saved
        // proposal asked: the proposal and its paid work come back first, and a line says the instruction waits.
        let waiting = Self.waitingInstruction(instruction, saved: saved.instruction, defaultInstruction: editor.defaultRewriteItem?.instruction)
        if waiting == nil { instruction = saved.instruction }
        draftPartialUseRemainingPhrases = saved.partialUseRemainingPhrases
        if paid {
            restoredProposal = saved
            if let draft = RewriteSavedProposalStore.load(draftProposalURL),
               draft.projectId == saved.projectId, draft.scope == saved.scope,
               draft.inputs == saved.inputs, draft.instruction == saved.instruction,
               draft.changes.map(\.change) == found {
                draftProposalData = try? RewriteSavedProposalStore.encode(draft)
            }
        } else {
            draftInstruction = saved.instruction
            draftProposalData = try? RewriteSavedProposalStore.encode(saved)
        }
        restoredTakesKept = Set(saved.patchRequests).intersection(adoptableJournalRequests()).count
        wordingFit.completed = true
        wordingFit.kept = Set(saved.kept)
        pricedAnyway = Set(saved.pricedAnyway)
        refreshContext()
        if let note = restoredPaidWorkNote { autoFix.notes.append(note) }
        if let waiting { autoFix.notes.append(Self.instructionWaitsNote(waiting)) }
        showReplyInTranscript()
        if var proposal = ownProposal {
            for (offset, change) in saved.changes.enumerated() {
                guard let index = proposal.changes.firstIndex(where: { $0.ordinal == offset + 1 }) else { continue }
                proposal.changes[index].state = change.transcriptState
            }
            editor.proposal = proposal
        }
        showProposal()
        if announce {
            let back = restoredPaidWorkNote ?? "Your Rewrite from before VoxClip closed is back."
            editor.announce(waiting.map { back + " " + Self.instructionWaitsNote($0) } ?? back)
        }
        return true
    }
    /// The instruction a restored proposal leaves waiting: `asked`, when it is neither empty, the default tone's
    /// (`EditorModel.defaultRewriteItem`, what an empty Ask field asks) nor the one the saved proposal answered.
    static func waitingInstruction(_ asked: String, saved: String, defaultInstruction: String?) -> String? {
        let trimmed = asked.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, asked != saved, asked != defaultInstruction else { return nil }
        return trimmed
    }
    /// "“Make it funnier” waits: Rewrite Again asks it, and asks first before your paid work goes."
    static func instructionWaitsNote(_ instruction: String) -> String {
        "“" + instruction + "” waits: Rewrite Again asks it, and asks first before your paid work goes."
    }
    /// A selection's reply as the AI wrote it: its diff against the selected words.
    func receivePassage(_ text: String) throws {
        receive(try VoiceLabWordDiff.diff(source: source, newText: text).hunks.map { RewriteChange(hunk: $0) })
    }
    /// The consent route a send takes (the one-time privacy consent, then the cost row on a key).
    func confirmSend() async -> Bool { await ConnectorConsentWait().confirm(consent) }
    func applyWordingFit(_ updates: [VoiceLabFitUpdate]) throws {
        guard var proposal = ownProposal else { throw CancellationError() }
        var next = changes
        for update in updates {
            guard next.indices.contains(update.ordinal - 1), next[update.ordinal - 1].hunk.kind == .voice,
                  let index = proposal.changes.firstIndex(where: { $0.ordinal == update.ordinal }) else { throw CancellationError() }
            if update.keepOriginal {
                proposal.changes[index].state = .excluded
                wordingFit.kept.insert(update.ordinal)
            } else {
                let old = next[update.ordinal - 1].hunk
                let tags = VoiceLabAudioTags.reanchored(old.audioTags, from: old.newTokens.joined(separator: " "), to: update.text)
                next[update.ordinal - 1].hunk = VoiceLabWordingFit.reword(old, text: update.text, tags: tags)
                let parts = [TranscriptChange.Part(next[update.ordinal - 1].hunk)]
                proposal.changes[index].parts = parts
                replyParts[update.ordinal] = parts
            }
        }
        let built = try RewriteReview.build(next.map(\.hunk), reviewInputs)
        changes = next; review = built
        editor.proposal = proposal
        showProposal()
    }
    /// Claude's words for a change from its thread (design.md §6.3 "Talk back to Claude"): once `editChange` has put them in
    /// the change's place, they are this reply's words for it, as a wording fit's or a re-ask's are, so the change is
    /// reviewed, priced and voiced at Keep as the AI wrote it (a change edited by hand still waits for a new run). A
    /// change the edit made of one part keeps that part; one it split gets a single part over its words, as a fit's
    /// `reword` makes. Nothing is sent, priced or paid here.
    func acceptThreadWords(_ ordinal: Int, text: String) throws {
        guard var proposal = ownProposal, changes.indices.contains(ordinal - 1), let index = proposal.changes.firstIndex(where: { $0.ordinal == ordinal }),
              proposal.changes[index].state == .pending else { throw CancellationError() }
        var next = changes
        let old = next[ordinal - 1].hunk, edited = proposal.changes[index]
        let hunk: VoiceLabDiffHunk
        if edited.parts.count == 1, let part = edited.parts.first {
            var made = VoiceLabDiffHunk(kind: part.kind, sourceWordIds: part.sourceWordIDs, newTokens: part.newTokens, correctedTexts: part.correctedTexts,
                                        absorbedItemIds: part.absorbedItemIDs, bridgeWordIds: part.bridgeWordIDs,
                                        sourceStartIndex: old.sourceStartIndex, sourceEndIndex: old.sourceEndIndex, anchorSeconds: old.anchorSeconds)
            made.audioTags = part.kind == .voice ? VoiceLabAudioTags.reanchored(old.audioTags, from: old.newTokens.joined(separator: " "),
                                                                                to: part.newTokens.joined(separator: " ")) : []
            hunk = made
        } else {
            var made = VoiceLabDiffHunk(kind: .voice, sourceWordIds: edited.span, newTokens: EditingPrimitives.splitWords(text), correctedTexts: [],
                                        absorbedItemIds: old.absorbedItemIds, bridgeWordIds: [], sourceStartIndex: old.sourceStartIndex,
                                        sourceEndIndex: old.sourceEndIndex, anchorSeconds: old.anchorSeconds)
            made.audioTags = VoiceLabAudioTags.reanchored(old.audioTags, from: old.newTokens.joined(separator: " "), to: text)
            hunk = made
            proposal.changes[index].parts = [TranscriptChange.Part(hunk)]
        }
        next[ordinal - 1].hunk = hunk
        let built = try RewriteReview.build(next.map(\.hunk), reviewInputs)
        changes = next; review = built; problem = ""
        replyParts[ordinal] = proposal.changes[index].parts
        pricedAnyway.remove(ordinal); wordingFit.kept.remove(ordinal); wordingFit.initialEstimates[ordinal] = nil
        guardBlocked[ordinal] = nil
        takePlanFailure = nil
        editor.proposal = proposal
        showProposal()
    }
    /// The voice whose calibration a phrase's estimate starts from (ADR-R43): the chosen voice, else the only calibrated one.
    var voiceCalibration: VoiceLabVoiceCalibration? { editor.app.rateCalibration(recordID: generation?.selectedVoiceID) }
    /// The ratios a phrase's multiplier reads for `model`: its voice's calibration, then this project's own samples.
    func rateSamples(_ model: String) -> [VoiceLabRateSample] {
        VoiceLabRateCalibration.samples(project: project, model: model, voice: voiceCalibration)
    }
    /// How far above the median four takes in five may run, for word budgets (`VoiceLabWordingFit.wordTarget`).
    func rateSpread(_ model: String) -> Double {
        VoiceLabRateCalibration.spread(project: project, model: model, voice: voiceCalibration)
    }
    /// One measured take: a sample for this project (under the current prior's key) and for its voice across projects.
    func recordSpeakingRate(model: String, recordID: String, take: UUID, measured: Double, baseline: Double) {
        guard !calibratedTakeIDs.contains(take) else { return }
        editor.app.recordRateCalibration(recordID: recordID, model: model, take: take.uuidString, measured: measured, estimated: baseline)
        let key = VoiceLabRateCalibration.projectKey(model)
        var next = editor.project
        let previous = next.voiceLab.speakingRateSamples?[key] ?? []
        if previous.contains(where: { $0.id == take.uuidString }) {
            calibratedTakeIDs.insert(take)
            return
        }
        let samples = VoiceLabWordingFit.recording(previous, id: take.uuidString, measured: measured, estimated: baseline)
        guard samples != previous else { return }
        calibratedTakeIDs.insert(take)
        if next.voiceLab.speakingRateSamples == nil { next.voiceLab.speakingRateSamples = [:] }
        next.voiceLab.speakingRateSamples?[key] = samples
        editor.document.replaceProject(next)
        if !editor.document.demo { editor.document.updateChangeCount(.changeDone) }
        project.voiceLab.speakingRateSamples = next.voiceLab.speakingRateSamples
        review = try? RewriteReview.build(changes.map(\.hunk), reviewInputs)
    }
    private func invalidate() {
        stopWordingFit(refresh: false)
        stopReask(refresh: false)
        autoFix.reset()
        takePlanFailure = nil
        speechContextOffer = nil; speechContextReview = nil; acceptedSpeechContext = nil; speechContextProblem = ""
        surroundingSentenceOrdinal = nil
        takePlan?.invalidate(); takePlan = nil
        generation?.invalidate(); generation = nil
        revision += 1; sending?.cancel()
        reviewing?.cancel(); reviewing = nil
    }
    /// A run has started on this session: a later run replaces what it showed.
    @ObservationIgnored private(set) var hasRun = false
    /// The transcript's proposal when it is this session's.
    var ownProposal: TranscriptProposal? { editor.proposal.flatMap { $0.id == proposalID ? $0 : nil } }
    #if DEBUG
    /// Makes `proposal` this session's own, as a reply's changes do (`showReplyInTranscript`): the DEBUG scenes and tests
    /// that build a proposal directly, so its changes get their Rewrite thread.
    func adopt(_ proposal: TranscriptProposal) {
        proposalID = proposal.id
        replyParts = Dictionary(proposal.changes.map { ($0.ordinal, $0.parts) }, uniquingKeysWith: { first, _ in first })
        editor.proposal = proposal
    }
    #endif
    /// Takes the session's proposal out of the transcript.
    func clearProposal() {
        if ownProposal != nil { editor.proposal = nil }
    }
    /// Shows what the run replaced again, with the transcript's proposal and its reviews, or closes a first run.
    /// A failed run has a proposal to go back to (R1x's "Back to the changes").
    var canRestoreReplaced: Bool { if case .proposal? = replaced?.shown.state { true } else { false } }
    func restoreReplaced() {
        guard let replaced else { editor.closeRewrite(returnFocus: false); return }
        self.replaced = nil
        changes = replaced.changes; review = replaced.review; setAside = replaced.setAside
        proposalID = replaced.proposalID; replyParts = replaced.replyParts; leftOutUnavailable = replaced.leftOutUnavailable
        if let proposal = replaced.proposal { editor.proposal = proposal }
        task.show(replaced.shown)
        if case .proposal = task.state { showProposal() }
    }
    /// Makes the reply's changes the transcript's proposal (design.md §6.3.5), numbered from 1 in transcript order. A
    /// voice change that can't be made is left out as R2 shows it (`showProposal`).
    func showReplyInTranscript() {
        let cut = editor.cutWordIDs
        let first = source.first { $0.kind == .word && !cut.contains($0.id) }?.id
        // A selection's insertion stands before the word that owns its source token, as an edit popover's rediff places it.
        let owners = source.flatMap { word in Array(repeating: word.id, count: max(1, EditingPrimitives.splitWords(word.text).count)) }
        let made = changes.enumerated().map { offset, change in transcriptChange(change, ordinal: offset + 1, first: first, owners: owners) }
        replyParts = Dictionary(made.map { ($0.ordinal, $0.parts) }, uniquingKeysWith: { first, _ in first })
        leftOutUnavailable = []
        guard !made.isEmpty else { proposalID = nil; return }
        let proposal = TranscriptProposal(clipID: project.edits.activeClipId, title: task.words.title, changes: made)
        proposalID = proposal.id
        editor.proposal = proposal
    }
    /// The transcript change for `change` at `ordinal`; an insertion stands where its reply placed it.
    func transcriptChange(_ change: RewriteChange, ordinal: Int, first: String? = nil, owners: [String]? = nil) -> TranscriptChange {
        let hunk = change.hunk
        var anchor: TranscriptChange.Anchor?
        if hunk.sourceWordIds.isEmpty {
            switch rewriteScope {
            case .selection:
                let owners = owners ?? source.flatMap { word in Array(repeating: word.id, count: max(1, EditingPrimitives.splitWords(word.text).count)) }
                anchor = owners.indices.contains(hunk.sourceStartIndex) ? .before(owners[hunk.sourceStartIndex]) : source.last.map { .after($0.id) }
            case .clip, .fullTake:
                let cut = editor.cutWordIDs
                let first = first ?? source.first { $0.kind == .word && !cut.contains($0.id) }?.id
                anchor = change.insertionAfterItemID.map(TranscriptChange.Anchor.after) ?? first.map(TranscriptChange.Anchor.before)
            }
        }
        return TranscriptChange(ordinal: ordinal, parts: [TranscriptChange.Part(hunk)], anchor: anchor)
    }
    /// Replaces the changes at `replacements` (by ordinal) with a re-ask's reply, leaves out `kept`, and removes `absorbed`
    /// (merged into a replacement), keeping every other change, its review and its parts as they are; changes after an
    /// absorbed one move up a number. Throws, changing nothing, when the review cannot be built again.
    func applyReask(replacing replacements: [Int: RewriteChange], keepingOriginal kept: Set<Int>, absorbing absorbed: Set<Int> = []) throws {
        guard var proposal = ownProposal else { throw CancellationError() }
        var next = changes
        for (ordinal, change) in replacements {
            guard next.indices.contains(ordinal - 1), let index = proposal.changes.firstIndex(where: { $0.ordinal == ordinal }) else { throw CancellationError() }
            next[ordinal - 1] = change
            var made = transcriptChange(change, ordinal: ordinal)
            made.state = proposal.changes[index].state == .kept && change.hunk.kind == .voice ? .kept : .pending
            proposal.changes[index] = made
            replyParts[ordinal] = made.parts
        }
        for ordinal in kept {
            guard let index = proposal.changes.firstIndex(where: { $0.ordinal == ordinal }) else { continue }
            proposal.changes[index].state = .excluded
        }
        // A merge: the absorbed changes go, and every later change moves up to stay numbered from 1 in transcript order.
        var renumber: [Int: Int] = [:]
        if !absorbed.isEmpty {
            var kept: [RewriteChange] = [], made: [TranscriptChange] = []
            for (offset, change) in next.enumerated() where !absorbed.contains(offset + 1) {
                let old = offset + 1, new = kept.count + 1
                renumber[old] = new
                kept.append(change)
                guard let shown = proposal.changes.first(where: { $0.ordinal == old }) else { throw CancellationError() }
                var moved = TranscriptChange(ordinal: new, parts: shown.parts, anchor: shown.anchor, state: shown.state)
                moved.reviewable = shown.reviewable
                made.append(moved)
            }
            next = kept
            proposal.changes = made
            proposal.focused = proposal.focused.flatMap { renumber[$0] } ?? made.first?.ordinal
        }
        let built = try RewriteReview.build(next.map(\.hunk), reviewInputs)
        if !absorbed.isEmpty {
            func moved(_ ordinals: Set<Int>) -> Set<Int> { Set(ordinals.compactMap { renumber[$0] }) }
            replyParts = Dictionary(replyParts.compactMap { key, value in renumber[key].map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
            pricedAnyway = moved(pricedAnyway); leftOutUnavailable = moved(leftOutUnavailable)
            guardBlocked = Dictionary(guardBlocked.compactMap { key, value in renumber[key].map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
            wordingFit.kept = moved(wordingFit.kept); wordingFit.frozen = moved(wordingFit.frozen)
            wordingFit.initialEstimates = Dictionary(wordingFit.initialEstimates.compactMap { key, value in renumber[key].map { ($0, value) } },
                                                     uniquingKeysWith: { first, _ in first })
            speechContextRefusedOrdinals = speechContextRefusedOrdinals.compactMap { renumber[$0] }
            surroundingSentenceOrdinal = nil
            takePlan?.invalidate(); takePlan = nil; takePlanOrdinals = []
            generation?.inputsChanged()
        }
        changes = next; review = built; problem = ""
        takePlanFailure = nil
        let touched = Set(replacements.keys.compactMap { absorbed.isEmpty ? $0 : renumber[$0] }).union(kept.compactMap { absorbed.isEmpty ? $0 : renumber[$0] })
        pricedAnyway.subtract(touched)
        wordingFit.kept.subtract(touched)
        for ordinal in touched { wordingFit.initialEstimates[ordinal] = nil }
        if surroundingSentenceOrdinal.map(touched.contains) == true { surroundingSentenceOrdinal = nil }
        editor.proposal = proposal
    }

    // MARK: The proposal

    /// The transcript's changes still pending that need no voice: cuts and text fixes the project does not hold yet.
    private var pendingFree: [TranscriptChange] {
        guard case .proposal = task.state else { return [] }
        let readings = editor.changeReadings
        return readings.filter { $0.change.isFree && $0.change.state == .pending && !$0.applied }.map(\.change)
    }
    /// R2's apply action (design.md R2's footers): "Apply {c} Changes" when only cuts and fixes are included, "Apply {k}
    /// Free Changes" beside voice changes the footer can't make; nil when the footer offers none.
    var applyTitle: String? {
        guard case .proposal = task.state, let primary = task.footer.primary, primary.id == "apply" else { return nil }
        return primary.title
    }
    static func applyTitle(free: Int, voice: Bool) -> String? {
        guard free > 0 else { return nil }
        return free == 1 ? (voice ? "Apply 1 Free Change" : "Apply 1 Change") : (voice ? "Apply \(free) Free Changes" : "Apply \(free) Changes")
    }
    /// The changes a new run discards: the proposal's, or in R3 those of the proposal set aside.
    var proposalCount: Int {
        switch task.state {
        case .proposal(let set): return set.items.count
        case .changed: return setAside?.proposal?.changes.count ?? 0
        default: return 0
        }
    }
    /// A change was edited in the popover (design.md §6.3.1: a new run asks first then).
    var hasEditedChanges: Bool {
        let proposal = task.state == .changed ? setAside?.proposal : ownProposal
        return proposal?.changes.contains { change in replyParts[change.ordinal].map { $0 != change.parts } ?? false } ?? false
    }
    func updateAudioTags(_ tags: [VoiceLabAudioTag], ordinal: Int) {
        guard changes.indices.contains(ordinal - 1) else { return }
        let original = changes[ordinal - 1].hunk.newTokens.joined(separator: " ")
        let displayed = editor.changeReadings.first { $0.change.ordinal == ordinal }?.text ?? original
        updateAudioTags([ordinal - 1: VoiceLabAudioTags.reanchored(tags, from: displayed, to: original)])
    }
    /// An expression on a phrase with no paid takes: the tags go into the phrase's changes, mapped through the plan's
    /// hunks. False when the phrase maps to none of them (a widened sentence) or nothing changed.
    @discardableResult func updateAudioTagsWithoutPlan(_ tags: [VoiceLabAudioTag], phrase: ClipTakePlan.Phrase) -> Bool {
        var remaining = tags
        var retained: [Bool] = []
        for annotation in phrase.audioTags {
            if let index = remaining.firstIndex(of: annotation) {
                retained.append(true)
                remaining.remove(at: index)
            } else { retained.append(false) }
        }
        var annotationIndex = 0
        var updates: [Int: [VoiceLabAudioTag]] = [:]
        for index in phrase.indices where takePlanOrdinals.indices.contains(index) {
            let change = takePlanOrdinals[index] - 1
            guard changes.indices.contains(change), changes[change].hunk.kind == .voice else { continue }
            updates[change] = changes[change].hunk.audioTags.filter { _ in
                defer { annotationIndex += 1 }
                return retained.indices.contains(annotationIndex) && retained[annotationIndex]
            }
        }
        if let last = updates.keys.max() {
            updates[last, default: []] += remaining.map {
                VoiceLabAudioTag(beforeToken: changes[last].hunk.newTokens.count, tag: $0.tag)
            }
        }
        return updateAudioTags(updates)
    }
    @discardableResult private func updateAudioTags(_ updates: [Int: [VoiceLabAudioTag]]) -> Bool {
        guard current, !isProposing, !updates.isEmpty,
              updates.keys.allSatisfy({ changes.indices.contains($0) && changes[$0].hunk.kind == .voice }) else { return false }
        let changed = updates.filter { index, tags in
            VoiceLabAudioTags.validated(tags, text: changes[index].hunk.newTokens.joined(separator: " ")) != changes[index].hunk.audioTags
        }
        guard !changed.isEmpty else { return false }
        stopWordingFit(refresh: false)
        if confirmPaidProposalChange(perform: { [weak self] in self?.updateAudioTags(changed) }) { return true }
        let requote = generation != nil
        takePlan?.invalidate(); takePlan = nil
        speechContextOffer = nil; speechContextReview = nil; acceptedSpeechContext = nil
        surroundingSentenceOrdinal = nil; takeQuotePhrase = nil
        reviewing?.cancel(); reviewing = nil
        revision += 1
        for (index, tags) in changed {
            changes[index].hunk.audioTags = VoiceLabAudioTags.validated(tags, text: changes[index].hunk.newTokens.joined(separator: " "))
        }
        do { review = try RewriteReview.build(changes.map(\.hunk), reviewInputs); problem = "" }
        catch { review = nil; problem = reported(error, stage: "review") }
        generation?.inputsChanged(prepareNewQuote: false)
        showProposal()
        if requote { makeTakes() }
        return true
    }
    var hasPaidTakes: Bool { takePlan?.generating == true || (takePlan?.spent.units ?? 0) > 0 || generation?.rows.isEmpty == false }
    /// Paid work that is not in the project yet and that closing, discarding or a stale plan must never drop unasked: the
    /// plan's takes while it is not retired (running or paid), the generation's takes, a phrase or whole-clip lip sync
    /// running or applied, and a whole clip's voice that is running or paid and not used. False once Use put it in.
    /// `hasPaidTakes` stays for the patch-only gates (`offersWholeClip`, a fresh takes plan).
    /// `workInProgress` also covers a Wording Fit request in flight, so a project switch never strands its response.
    var workInProgress: Bool {
        isProposing || isReasking || task.state == .running || takesBusy || finishingTakeAcceptance || wordingFit.running
            || generation?.workInProgress == true || takePlan?.lipsync.running == true
            || wholeClip?.running == true || wholeClipPlan?.lipsync.running == true
    }

    var hasPaidWork: Bool {
        guard !paidWorkUsed else { return false }
        return hasPaidPatchWork || wholeClipPlan?.lipsync.hasPaidWork == true
            || wholeClip.map { $0.running || ($0.spent > 0 && $0.phase != .used && $0.phase != .choose) } == true
    }
    /// The patch's own paid work, which its stale plan keeps and its questions name: the plan's running or paid takes
    /// while it is not retired, the generation's takes and the plan's lip sync. A whole clip's paid voice is not part of
    /// it, so an inclusion or an edit beside the scope never asks about takes that don't exist (`hasPaidWork` adds it).
    var hasPaidPatchWork: Bool {
        guard !paidWorkUsed else { return false }
        let patch = takePlan.map { !$0.isRetired && ($0.generating || $0.spent.units > 0) } ?? false
        return patch || generation?.rows.isEmpty == false || takePlan?.lipsync.hasPaidWork == true
    }
    /// What R3 says stays, and the pronoun for it: the paid takes (`paidTakesKept`), or ("Your paid whole-clip voice is
    /// kept", "it") when the whole clip is the only paid work.
    var paidWorkKept: (kept: String, pronoun: String) {
        if !hasPaidPatchWork, wholeClip.map({ $0.running || $0.spent > 0 }) == true { return ("Your paid whole-clip voice is kept", "it") }
        return paidTakesKept
    }
    /// The patch's paid takes as a stop names them: ("Your 3 paid takes (≈ $0.12) are kept", "them"), ("Your paid take
    /// is kept", "it"), or ("Your paid takes are kept", "them") while the first are still being made.
    var paidTakesKept: (kept: String, pronoun: String) {
        let takes = paidTakeCount > 0 ? paidTakeCount : restoredPendingTakes
        let usd = takePlan.flatMap { $0.isRetired ? nil : $0.spent.usd }
        let cost = usd.map { $0 > 0 ? " (" + VoiceLabCostPresentation.format($0) + ")" : "" } ?? ""
        if takes == 1 { return ("Your paid take\(cost) is kept", "it") }
        if takes > 1 { return ("Your \(takes) paid takes\(cost) are kept", "them") }
        return ("Your paid takes\(cost) are kept", "them")
    }
    /// Discard Takes, the one way paid takes go apart from closing (an edit outside the scope moved their windows, or a
    /// change they voice was left out): the plan stops if it runs, then goes with its takes and lip sync, and a fresh
    /// price is prepared for the changes as they are now.
    func discardPaidTakes() {
        let discard: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            discardPaidPlan { [weak self] in self?.generation?.inputsChanged() }
        }
        guard takesBusy, let plan = takePlan else { discard(); return }
        takesTask = Task { [weak self] in
            await plan.stop()
            guard let self, isOpen, takePlan === plan else { return }
            discard()
        }
    }
    var currentSynthesisModel: String? {
        takePlan.flatMap { $0.isRetired ? nil : $0.modelID } ?? generation?.selectedModelID ?? synthesisModel
    }
    /// The paid takes a change of words discards: the take plan's cloned-voice takes and the generation's rows. Zero
    /// while the first takes are still being made.
    var paidTakeCount: Int {
        let planned = takePlan?.phrases.reduce(0) { $0 + $1.takes.filter { $0.source == .clonedVoice }.count } ?? 0
        return planned + (generation?.rows.count ?? 0)
    }
    /// Asks before the proposal's work goes, inline in the Rewrite job's footer: "Discard this change?" / "Discard these
    /// {c} changes?" with Keep Working and Discard Changes. For a thread version that waits (`waiting`, design.md §6.3
    /// "Talk back to Claude", "Paid takes") only the change's paid takes go, so it names them instead: "Discard 2 paid
    /// takes for change 3?" with Keep Working and Discard Takes and Continue, and the question's owner is the version.
    func confirmDiscardChanges(waiting: RewriteThreadState.Waiting? = nil, perform: @escaping @MainActor () -> Void) {
        let count = proposalCount, owner = waiting?.token
        let question = waiting.map { RewriteThreadDisplay.discardTakesQuestion(takes: $0.takes, ordinal: $0.key.ordinal) }
            ?? (count == 1 ? "Discard this change?" : "Discard these \(count) changes?")
        task.ask(PanelConfirm(question: question,
            cancel: PanelAction(id: "keepWorking", title: "Keep Working") { [weak self] in self?.task.dismissConfirm() },
            confirm: PanelAction(id: "discardChanges", title: waiting == nil ? "Discard Changes" : "Discard Takes and Continue") { [weak self] in
                guard let self, isOpen, task.confirm?.confirm.id == "discardChanges", task.confirm?.owner == owner else { return }
                task.dismissConfirm()
                perform()
            }, owner: owner))
        if editor.app.shell.editor === editor, !editor.app.shell.viewerShown { editor.app.shell.toggleViewer() }
        editor.announce(question)
    }
    /// Whether a change of the proposal must first discard paid takes (`confirmPaidProposalChange` asks then): this
    /// Rewrite's own, or those saved before VoxClip closed that Make Takes would adopt for these words.
    var changeNeedsDiscard: Bool { (hasPaidTakes || restoredTakesPending) && !applyingTextFixesOnly }
    func confirmPaidProposalChange(waiting: RewriteThreadState.Waiting? = nil, perform: @escaping @MainActor () -> Void) -> Bool {
        guard changeNeedsDiscard else { return false }
        confirmDiscardChanges(waiting: waiting) { [weak self] in
            guard let self, current else { return }
            if takesBusy, let plan = takePlan {
                takesTask = Task { [weak self] in
                    await plan.stop()
                    guard let self, current, takePlan === plan else { return }
                    discardPaidPlan(perform: perform)
                }
            } else { discardPaidPlan(perform: perform) }
        }
        return true
    }
    private func discardPaidPlan(perform: @MainActor () -> Void) {
        takePlan?.invalidate(); takePlan = nil
        generation?.invalidate()
        // The user let the takes go: those saved before a relaunch go too, and the saved record with them.
        letGoOfRestoredTakes()
        speechContextOffer = nil; speechContextReview = nil; acceptedSpeechContext = nil
        surroundingSentenceOrdinal = nil; takeQuotePhrase = nil
        perform()
        showProposal()
    }
    /// The proposal has phrases in your voice and Voice Lab is on: R2's Beta tag shows (design.md §6.3.4).
    var showsVoiceLab: Bool { review?.voiceHunks.isEmpty == false && editor.app.voiceLabRewriteEnabled }
    /// Text fixes applied from a mixed proposal by "Apply N text fixes" while Rewrite stays open on Claude's new words.
    var appliedTextFixCount: Int {
        guard let application = textFixApplication, let proposal = ownProposal, proposal.id == application.proposalID else { return 0 }
        return proposal.changes.count { $0.state == .kept && application.ordinals.contains($0.ordinal) }
    }

    @discardableResult func applyTextFixesKeepingVoice(closing: Bool = false) -> Bool {
        guard current, !isProposing, let proposal = ownProposal, case .proposal(let set) = task.state,
              !pendingNewWords(in: set).isEmpty, !hasPaidWork else { return false }
        let ordinals = Set(pendingFree.map(\.ordinal))
        let finish = RewriteFinishUndo(self, review: .text, isFinished: closing)
        guard !ordinals.isEmpty, editor.withRewriteFinish(finish, { editor.keepAllChanges(textOnly: true) }) else { return false }
        textFixApplication = TextFixApplication(proposalID: proposal.id, ordinals: ordinals, project: editor.project, finish: finish)
        showProposal()
        if !closing { editor.announce(task.headline.text) }
        if let proposal = ownProposal { persistDraft(changes, proposal: proposal, in: editor.project) }
        return true
    }

    var pendingTextFixFinish: RewriteFinishUndo? {
        guard appliedTextFixCount > 0, editor.project == textFixApplication?.project else { return nil }
        return textFixApplication?.finish
    }

    var undoTextFixesAction: PanelAction? {
        guard let undo = textFixesUndoManager else { return nil }
        return PanelAction(id: "undoTextFixes", title: "Undo") { [weak self, weak undo] in
            guard let self, let undo, current, textFixesUndoManager === undo else { return }
            undo.undo()
            showProposal()
            if let restored = ownProposal { persistDraft(changes, proposal: restored, in: editor.project) }
        }
    }

    private var textFixesUndoManager: UndoManager? {
        guard let proposal = ownProposal, appliedTextFixCount > 0, editor.project == textFixApplication?.project,
              let undo = editor.undoManager, undo.canUndo, undo.undoActionName == proposal.title else { return nil }
        return undo
    }

    /// Applies every change still pending (Keep All) as one undo step named for the scope ("Rewrite clip 1", design.md
    /// R2), announces "Applied {c} changes", closes Rewrite and moves focus to the first changed word. Voice changes that
    /// wait are left out first: nothing voices them once Rewrite closes.
    @discardableResult func applyFreeChanges() -> Bool {
        guard current, !isProposing, var proposal = ownProposal else { return false }
        let free = pendingFree
        guard !free.isEmpty else { return false }
        let original = proposal
        let finish = RewriteFinishUndo(self, review: .text)
        let first = free.compactMap(\.span.first).min { (editor.index($0) ?? 0) < (editor.index($1) ?? 0) }
        for index in proposal.changes.indices where !proposal.changes[index].isFree && proposal.changes[index].state == .pending {
            proposal.changes[index].state = .excluded
        }
        editor.proposal = proposal
        guard editor.withRewriteFinish(finish, { editor.keepAllChanges() }) else { return false }
        if unappliedDraftVoice(in: original).isEmpty {
            forgetDraft()
        } else {
            var remaining = original
            for index in remaining.changes.indices where remaining.changes[index].isFree && remaining.changes[index].state == .pending {
                remaining.changes[index].state = .kept
            }
            persistDraft(changes, proposal: remaining, in: editor.project)
        }
        finish?.captureFinishedDraft(from: self)
        skipDraftOnClose = true
        if applyingTextFixesOnly {
            editor.closingUnasked { editor.closeRewrite(returnFocus: false) }
        } else {
            editor.closeRewrite(returnFocus: false)
        }
        if let first { editor.select(first) }
        focusTranscript(in: editor.window)
        return true
    }
    /// Uses the selected take with the free changes still pending, one undo step (Use Takes), and closes Rewrite. It waits
    /// for a review being built again: when that moved a window, the takes no longer fit and are not used. A phrase whose
    /// take can't go into the video keeps the speaker's audio, says why once, and Use goes on with the rest (MVP32 Clip 7:
    /// the Review card's only button repeated the failure).
    @discardableResult func acceptTakes(settling: Int? = nil) async -> Bool {
        if let reviewing { await reviewing.value }
        if let takePlan {
            var output: ClipTakePlan.Acceptance?
            do {
                // A stale Use says so and keeps the takes (the plan is not retired): an undo makes them current again.
                guard voiceSpendCurrent else { throw ClipTakePlan.Failure.stale }
                let made = try await takePlan.acceptance()
                output = made
                finishingTakeAcceptance = true
                defer { finishingTakeAcceptance = false }
                while self.takePlan === takePlan, let reviewing { await reviewing.value }
                guard self.takePlan === takePlan else { return false }
                guard voiceSpendCurrent, takePlan.stillCurrent else { throw ClipTakePlan.Failure.stale }
                let cuts = pendingFree.filter { $0.kind == .cut }.count
                let fixes = pendingFree.filter { $0.kind == .fix }.count
                let used = takePlan.phrases.filter { $0.selected?.row.selectable == true }
                let usedPhraseIDs = Set(made.phraseIDs)
                func ordinals(for indices: [Int]) -> [Int] {
                    indices.compactMap { takePlanOrdinals.indices.contains($0) ? takePlanOrdinals[$0] : nil }
                }
                let usedOrdinals = Set(ordinals(for: takePlan.phrases.filter { usedPhraseIDs.contains($0.id) }.flatMap(\.indices)))
                let unused = takePlan.phrases.filter { !usedPhraseIDs.contains($0.id) }
                let unusedTakes = unused.flatMap { phrase in
                    phrase.takes.filter { $0.source == .clonedVoice && $0.row.receipt != nil }.map(\.row)
                }
                let first = (pendingFree.compactMap(\.span.first) + made.segments.compactMap(\.replace.firstWordId))
                    .min { (editor.index($0) ?? 0) < (editor.index($1) ?? 0) }
                let finish = RewriteFinishUndo(self, review: .takes)
                try editor.withRewriteFinish(finish) {
                    try ownEdit { try editor.applyVoiceLab(made.segments, assets: made.assets, voice: made.voice,
                        scope: rewriteScope, localCommands: localCommands, videoAssets: made.videoAssets, binding: versionTake?.bind) }
                }
                // The paid work is in the project now: closing Rewrite drops nothing paid.
                paidWorkUsed = true
                forgetSavedProposal()
                var remainingPhrases = 0
                var remainingOrdinals = ownProposal.map { unappliedDraftVoice(in: $0).subtracting(usedOrdinals) } ?? []
                if var remaining = ownProposal, !remainingOrdinals.isEmpty {
                    if !usedOrdinals.isEmpty {
                        for phrase in unused {
                            let phraseOrdinals = ordinals(for: phrase.indices)
                            if !remainingOrdinals.isDisjoint(with: phraseOrdinals) {
                                remainingPhrases += 1
                                remainingOrdinals.subtract(phraseOrdinals)
                            }
                        }
                        remainingPhrases += remainingOrdinals.count
                    }
                    for index in remaining.changes.indices where remaining.changes[index].isFree {
                        if remaining.changes[index].state == .pending { remaining.changes[index].state = .kept }
                    }
                    persistDraft(changes, proposal: remaining, in: editor.project, omitting: usedOrdinals, retaining: unusedTakes,
                        partialUseRemainingPhrases: remainingPhrases > 0 ? remainingPhrases : nil)
                } else {
                    forgetDraft()
                }
                editor.finishVoiceRewrite(phrases: used, segments: made.segments, voice: made.voice,
                    spent: takePlan.spent, scope: task.words, cuts: cuts, fixes: fixes, remainingPhrases: remainingPhrases)
                finish?.captureFinishedDraft(from: self)
                skipDraftOnClose = true
                if finish != nil {
                    takePlan.releaseUnusedJournalClaims(usedPhraseIDs: usedPhraseIDs)
                    editor.suspendFinishedReview(self)
                    focusTranscript(in: editor.window)
                } else { editor.closeRewrite() }
                if let first { editor.select(first) }
                if remainingPhrases > 0 { editor.announcedRewriteDraftScopes.insert(savedProposalScope) }
                return true
            } catch {
                // MVP32 Clip 7: this failure wrote nothing to the log, so its case could not be read afterwards.
                logFailure(error, stage: "use")
                // Chat refused to bind the take to its version: the takes and their receipts stay here. A withdrawn
                // version can't take it any more, so Use places it as an ordinary Rewrite edit from now on.
                if let refusal = error as? AgentTurns.Refusal {
                    if refusal == .unavailable(AgentTurns.withdrawnTake) { versionTake = nil }
                    problem = Self.versionTakeCopy(refusal)
                    return false
                }
                // Each retry settles at least one more phrase, so it ends within the plan's phrase count.
                let remaining = settling ?? takePlan.phrases.count
                if remaining > 0, voiceSpendCurrent, self.takePlan === takePlan, let phrases = unusablePhrases(error, output: output), !phrases.isEmpty {
                    keepUnusable(phrases, plan: takePlan)
                    if takePlan.phrases.contains(where: { !$0.leftOut && $0.selected?.row.selectable == true }) {
                        return await acceptTakes(settling: remaining - 1)
                    }
                    showProposal()
                    return false
                }
                if case ClipTakePlan.Failure.stale? = error as? ClipTakePlan.Failure, self.takePlan === takePlan {
                    // What changed, the paid takes kept and the way back; with paid takes the footer also asks Keep
                    // Working or Discard Takes, so Undo is not the only way on.
                    let stop = staleStop(takePlan)
                    problem = ClipTakePlan.copy(stop); takePlanFailure = stop
                    if stop.kept != nil, case .proposal = task.state { askToDiscardTakes(problem) }
                    return false
                }
                problem = ClipTakePlan.copy(error); takePlanFailure = error; return false
            }
        }
        return false
    }
    /// The phrases whose takes keep Use from going on: the one the recipe builder refused, or, when the project refused
    /// the set, each phrase whose leaving out lets the others in (one phrase at a time, then each alone). Every used phrase
    /// when nothing narrower lets the rest in. Nil for a failure that is not about the takes (stale, cancelled, no choice).
    /// Why a tagged session's take didn't go on its version; the takes stay in Rewrite.
    static func versionTakeCopy(_ refusal: AgentTurns.Refusal) -> String {
        switch refusal {
        case .unavailable(let reason): reason
        case .conflict, .confirmationRequired: "A later change touches these words. Undo it first, then use the take."
        default: "This take couldn't go on its version. The take is kept here."
        }
    }

    func unusablePhrases(_ error: any Error, output: ClipTakePlan.Acceptance?) -> [Int]? {
        if case ClipTakePlan.Failure.unusable(let phrases) = error { return phrases }
        guard !(error is ClipTakePlan.Failure), !(error is CancellationError), let output, output.phraseIDs.count == output.segments.count else { return nil }
        let all = Array(output.segments.indices)
        func accepts(_ indices: [Int]) -> Bool {
            guard !indices.isEmpty else { return true }
            let part = output.only(indices)
            return editor.acceptsVoiceLab(part.segments, assets: part.assets, voice: part.voice, scope: rewriteScope,
                                          localCommands: localCommands, videoAssets: part.videoAssets)
        }
        var culprits = all.filter { index in all.count > 1 && accepts(all.filter { $0 != index }) }
        if culprits.isEmpty { culprits = all.filter { !accepts([$0]) } }
        if culprits.isEmpty { culprits = all }
        return culprits.map { output.phraseIDs[$0] }
    }
    /// Keeps these phrases as recorded, with one line of why in the automatic notes (design.md R2, ADR-R40's settle).
    private func keepUnusable(_ phrases: [Int], plan: ClipTakePlan) {
        for phrase in phrases { plan.leaveOut(phrase: phrase) }
        takePlanFailure = nil; problem = ""
        noteUnusable(phrases)
    }
    /// The one line for phrases kept as recorded because their takes can't go into the video, said once.
    func noteUnusable(_ phrases: [Int]) {
        let copy = ClipTakePlan.copy(ClipTakePlan.Failure.unusable(phrases: phrases))
        guard !autoFix.notes.contains(copy) else { return }
        autoFix.notes.append(copy)
        editor.announce(copy)
        if isOpen, case .proposal = task.state { showProposal() }
    }
    /// The session's own edit: `follow` does not take it for an edit in the scope.
    private func ownEdit<T>(_ edit: () throws -> T) rethrows -> T {
        applying = true
        defer { applying = false }
        return try edit()
    }
    /// Rewrite's own commit of the whole clip (Use Whole Clip, Use the Voice Without Lip Sync), which leaves the session open
    /// on its card: `follow` doesn't take it for an edit in the scope (it used to show R3, "Nothing was applied", over a
    /// commit that went in), and the session moves on to the committed project, so the card shows it used and an edit after
    /// it is followed from there. The editor's Undo and Redo of that one step are followed as the card's own
    /// (`followOwnCommit`).
    func commitOwnEdit(restoringFinish: Bool = true, _ edit: () throws -> Void) rethrows {
        let before = project
        let finish = restoringFinish ? RewriteFinishUndo(self, review: .wholeClip) : nil
        try editor.withRewriteFinish(finish) { try ownEdit(edit) }
        wholeFinishUndo = finish
        let after = editor.project.scoped(to: project.edits.activeClipId)
        ownCommit = OwnCommit(before: before, after: after)
        project = after; derive()
    }

    func captureWholeClipFinishedDraft() {
        wholeFinishUndo?.captureFinishedDraft(from: self)
    }
    /// The editor's Undo (⌘Z) of Rewrite's own whole-clip commit puts the card back where Use was clicked, its paid voice and
    /// lip sync unused again: closing asks first, the saved record is written again, so a relaunch offers them back, and
    /// Use puts them in again for free. Redo puts the commit back, and the card is used again. True when `next` is either.
    private func followOwnCommit(_ next: Project) -> Bool {
        guard let commit = ownCommit, let whole = wholeClip, !whole.running, case .proposal = task.state else { return false }
        let scoped = inside(next)
        let undo = whole.phase == .used && scoped == inside(commit.before)
        let redo = whole.useWasUndone && scoped == inside(commit.after)
        guard undo || redo else { return false }
        // The project first: the record written again is the one a relaunch over this project reads.
        project = next; derive()
        if undo { whole.useUndone() } else { whole.useRedone() }
        refreshWholeClipPanel()
        return true
    }
    /// The free changes still pending as edit commands: cuts of words not cut yet, and corrections.
    var localCommands: [EditCommand] { pendingFree.flatMap(editor.commands) }
    @ObservationIgnored private var skipDraftOnClose = false

    func discardDraft() {
        skipDraftOnClose = true
        forgetMatchingDraft()
    }

    private func unappliedDraftVoice(in proposal: TranscriptProposal) -> Set<Int> {
        Set(proposal.changes.filter { !$0.isFree && ($0.state != .excluded || leftOutUnavailable.contains($0.ordinal)) }.map(\.ordinal))
    }

    func suspendFinishedReview() {
        isOpen = false
        takePlan?.stopAudition()
        wholeClipPlan?.stopAudition()
        phraseMicrophone.cancel()
        clearProposal()
    }

    func canResumeFinishedReview(on project: Project) -> Bool {
        guard !isOpen else { return false }
        if wholeFinishUndo != nil, let ownCommit, let whole = wholeClip {
            return !whole.running && (whole.phase == .used || whole.useWasUndone) && inside(project) == inside(ownCommit.before)
        }
        return takePlan?.isRetired == false && inside(project) == inside(self.project)
    }

    func resumeFinishedReview(proposal: TranscriptProposal?, draftData: Data?) {
        isOpen = true
        paidWorkUsed = false
        skipDraftOnClose = false
        draftProposalData = draftData
        editor.proposal = proposal
        if !followOwnCommit(editor.project.scoped(to: project.edits.activeClipId)) { showProposal() }
    }

    func closeReappliedFinish(paid: Bool) {
        skipDraftOnClose = true
        if paid { forgetSavedProposal() }
        editor.discardRewrite(returnFocus: false)
    }

    func close() {
        guard isOpen else { return }
        if wholeFinishUndo != nil, wholeClip?.phase == .used {
            suspendFinishedReview()
            return
        }
        if !skipDraftOnClose, let proposal = ownProposal ?? setAside?.proposal, !changes.isEmpty {
            if proposal.changes.allSatisfy({ $0.isFree && $0.state == .kept }) {
                forgetMatchingDraft()
            } else {
                persistDraft(changes, proposal: proposal)
            }
        }
        isOpen = false; phraseMicrophone.cancel(); invalidate(); actionTask?.cancel(); takesTask?.cancel()
        wholeClip?.cancel(); wholeClipPlan?.invalidate()
        clearProposal()
    }

    // MARK: R3

    /// Follows a project change the editor made (design.md R3, impl-plan §3.3). An edit outside the scope moves the
    /// session on. One inside it sets an open proposal aside and shows R3, and stops a run; before a run it moves the
    /// session on, as the next run reads the scope again. In R3, an undo back to the proposal's revision shows it again
    /// with every inclusion and take. Another transcript or video, or a clip that is gone, closes the session.
    func follow(_ next: Project, name: String = "") {
        guard isOpen, !applying else { return }
        if wordingFit.running || wordingFit.awaitingApproval { stopWordingFit(refresh: false) }
        if isReasking { stopReask(refresh: false) }
        let next = next.scoped(to: project.edits.activeClipId)
        let before = inside(project), after = inside(next)
        if after.transcript != before.transcript || after.media.source != before.media.source || !Self.scopeExists(rewriteScope, in: next) {
            editor.closeRewrite(returnFocus: false)
            return
        }
        if followOwnCommit(next) { return }
        if task.state == .changed, let draft = setAsideDraft {
            _ = restoreMatchingSetAsideDraft(draft, in: next)
            return
        }
        let wordingMatches = after == before
        let paidReviewMatches = !wordingMatches && hasPaidWork && voiceIdentity(next) == voiceIdentity(project)
        if task.state == .changed {
            guard wordingMatches || (paidReviewMatches && setAside?.proposal == nil) else {
                recheckSetAsidePlan(in: next, voiceMatches: paidReviewMatches)
                return
            }
            if next == project { recheckSetAsidePlan(in: next, voiceMatches: true) }
            move(to: next)
            if let setAside {
                self.setAside = nil
                if let proposal = setAside.proposal { editor.proposal = proposal }
                task.show(setAside.shown)
                // The editor reads the edit after this (`EditorModel.refresh`); the list follows it, and the
                // transcript's reviews, from there.
                Task { @MainActor [weak self] in
                    guard let self, isOpen, case .proposal = task.state else { return }
                    showProposal()
                }
            }
            return
        }
        guard !wordingMatches else { move(to: next); return }
        if reviews(next, name: name) {
            move(to: next, preservingOwnWords: before.edits.cutWordIds == after.edits.cutWordIds
                && before.edits.corrections != after.edits.corrections)
            return
        }
        switch task.state {
        case .proposal where ownProposal != nil || !paidReviewMatches:
            let takePlanInputs = hasPaidPatchWork ? (commands: localCommands, ordinals: includedVoice) : nil
            setAside = SetAside(proposal: ownProposal, shown: task.shown, takePlanInputs: takePlanInputs)
            clearProposal()
            showChanged()
            recheckSetAsidePlan(in: next, voiceMatches: paidReviewMatches)
        case .running:
            if !sendApproved { invalidate() }
            setAside = nil
            showChanged()
        default:
            move(to: next)
        }
    }
    private func restoreMatchingSetAsideDraft(_ draft: RewriteSavedProposal, in next: Project) -> Bool {
        guard Self.inputsDigest(inside(Self.asReopened(next))) == draft.inputs else { return false }
        setAsideDraft = nil
        project = next; derive()
        return restore(draft, paid: false)
    }

    private func recheckSetAsidePlan(in next: Project, voiceMatches: Bool) {
        guard setAside?.takePlanInputs != nil, hasPaidPatchWork, let plan = takePlan, let baseline = takePlanReview else { return }
        guard voiceMatches else {
            reviewing?.cancel(); reviewing = nil
            return
        }
        rebuildReview(baseline.hunks, inputs: reviewInputs(for: next, transcript: Self.corrected(next))) { [self] built in
            guard plan === takePlan, !plan.isRetired else { return }
            followTakeReview(try? built.get(), plan: plan)
        }
    }
    private func recheckTakeInclusion() {
        guard reviewing == nil, hasPaidPatchWork, let plan = takePlan, !plan.isRetired, takePlanReview != nil else { return }
        if setAside?.takePlanInputs != nil {
            let next = editor.project.scoped(to: project.edits.activeClipId)
            recheckSetAsidePlan(in: next, voiceMatches: voiceIdentity(next) == voiceIdentity(project))
        } else {
            followTakeReview(review, plan: plan)
        }
    }
    private func followTakeReview(_ fresh: RewriteReview?, plan: ClipTakePlan) {
        let ordinals = plan.phrases.filter { !$0.leftOut }.flatMap(\.indices)
            .compactMap { takePlanOrdinals.indices.contains($0) ? takePlanOrdinals[$0] : nil }
        let matches = takePlanReview.flatMap { fresh?.makesTheSameTakes(as: $0, including: ordinals) } ?? false
        followTakeWindows(moved: !ordinals.isEmpty && !matches)
    }
    /// Moves the session on to `next`, past an edit outside the scope, which never waits for Core (impl-plan §3.1). A
    /// voice change's window can read the kept words and pauses beside the scope, so the review is built again off the
    /// main actor (`reviewing`); when a window or patch text moved, takes made for the old ones no longer fit
    /// (`inputsChanged`). A review that failed so leaves the proposal's phrases out with its problem (`voiceUnavailable`),
    /// and the next such edit tries again. Cuts and fixes read nothing outside the scope.
    /// A plan holding paid work keeps its takes, lip sync and speech context. Its currency checks the original voice
    /// identity and whether the rebuilt review moves its windows (`takeWindowsMoved`); an undo can make it current
    /// again. A plan with nothing paid is priced again, as before.
    private func move(to next: Project, preservingOwnWords: Bool = false) {
        guard next != project else { return }
        let keptPlan = hasPaidPatchWork ? takePlan : nil
        let requote = takePlan != nil && keptPlan == nil
        let ownWords: [Set<Int>: String] = preservingOwnWords && requote ? takePlan?.phrases.reduce(into: [:]) { drafts, phrase in
            let ordinals = voiceChangeOrdinals(for: phrase)
            if phrase.wording == .ownWords, !ordinals.isEmpty { drafts[ordinals] = phrase.ownWords }
        } ?? [:] : [:]
        if keptPlan == nil {
            takePlanFailure = nil
            speechContextOffer = nil; speechContextReview = nil; acceptedSpeechContext = nil; speechContextProblem = ""
            surroundingSentenceOrdinal = nil
            takePlan?.invalidate(); takePlan = nil
        }
        project = next; derive()
        let previous = review
        guard previous.map({ !$0.voiceHunks.isEmpty }) ?? changes.contains(where: { $0.hunk.kind == .voice }) else { return }
        rebuildReview(changes.map(\.hunk), inputs: reviewInputs) { [self] built in
            let kept = keptPlan.flatMap { $0 === takePlan && !$0.isRetired ? $0 : nil }
            switch built {
            case .success(let fresh):
                review = fresh; problem = ""
                if let kept {
                    followTakeReview(fresh, plan: kept)
                } else if !ownWords.isEmpty {
                    generation?.inputsChanged(prepareReplacementQuote: { [weak self] in
                        await self?.prepareTakes(preserving: ownWords)
                    })
                } else if requote || previous.map({ !fresh.makesTheSameTakes(as: $0) }) ?? true { generation?.inputsChanged() }
            case .failure(let error):
                review = nil; problem = reported(error, stage: "review")
                if let kept { followTakeReview(nil, plan: kept) } else { generation?.inputsChanged() }
            }
        }
    }
    private func rebuildReview(_ hunks: [VoiceLabDiffHunk], inputs: RewriteReview.Inputs,
                               finish: @escaping (Result<RewriteReview, Error>) -> Void) {
        reviewing?.cancel()
        let version = revision
        reviewing = Task { [self] in
            let built = try? await offMain { Result { try RewriteReview.build(hunks, inputs) } }
            guard !Task.isCancelled else { return }
            reviewing = nil
            guard let built, isOpen, revision == version else { return }
            finish(built)
        }
    }
    /// A rebuilt review moved the kept plan's windows, or an undo moved them back. Moved: the takes are stale, nothing new
    /// is quoted for them, and the footer asks Keep Working (the default) or Discard Takes. Back: they are current again.
    private func followTakeWindows(moved: Bool) {
        guard moved != takeWindowsMoved else { return }
        takeWindowsMoved = moved
        if moved {
            generation?.inputsChanged(prepareNewQuote: false)
            let kept = paidTakesKept
            askToDiscardTakes(ClipTakePlan.StaleStop(cause: .beside(staleBeside), kept: kept.kept, pronoun: kept.pronoun).copy)
        } else if task.confirm?.confirm.id == "discardTakes" {
            task.dismissConfirm()
        }
        if isOpen, case .proposal = task.state { showProposal() }
    }
    /// Kept takes that are current again (an undo, the voice or a setting back) drop their stale stop and its Discard
    /// Takes question, so the footer offers Use again (`showProposal`).
    func followCurrentTakes() {
        guard let plan = takePlan, !plan.isRetired, plan.stillCurrent else { return }
        if let stop = takePlanFailure as? ClipTakePlan.StaleStop {
            if problem == ClipTakePlan.copy(stop) { problem = "" }
            takePlanFailure = nil
        }
        if task.confirm?.confirm.id == "discardTakes" { task.dismissConfirm() }
    }
    /// The footer's inline question over paid takes that no longer fit: Keep Working keeps them (stale, listed, kept until
    /// Rewrite closes); Discard Takes drops them for a fresh price (`discardPaidTakes`).
    func askToDiscardTakes(_ question: String) {
        task.ask(PanelConfirm(question: question,
            cancel: PanelAction(id: "keepWorking", title: "Keep Working") { [weak self] in self?.task.dismissConfirm() },
            confirm: PanelAction(id: "discardTakes", title: "Discard Takes") { [weak self] in
                guard let self, isOpen, task.confirm?.confirm.id == "discardTakes" else { return }
                task.dismissConfirm()
                discardPaidTakes()
            }))
        editor.announce(question)
    }
    /// An edit that only keeps changes of the session's proposal, or takes a Keep back (V14's "Keep change {i}" and Keep
    /// All, named for the proposal, and their undo and redo): every word inside the scope it changes is one of those
    /// changes'. It reviews the proposal and is not an edit to the scope (design.md R3).
    private func reviews(_ next: Project, name: String) -> Bool {
        guard case .proposal = task.state, let proposal = ownProposal else { return false }
        let named = name == proposal.title ? proposal.changes : proposal.changes.filter { name == "Keep change \($0.ordinal)" }
        guard !named.isEmpty else { return false }
        let words = Set(named.flatMap { $0.parts.flatMap(\.sourceWordIDs) })
        var before = inside(project), after = inside(next)
        let cuts = Set(before.edits.cutWordIds).symmetricDifference(after.edits.cutWordIds)
        let corrections = Set(before.edits.corrections.keys).union(after.edits.corrections.keys).filter { before.edits.corrections[$0] != after.edits.corrections[$0] }
        guard cuts.union(corrections).isSubset(of: words) else { return false }
        before.edits.cutWordIds = []; after.edits.cutWordIds = []
        before.edits.corrections = [:]; after.edits.corrections = [:]
        return before == after
    }
    private static func scopeExists(_ scope: RewriteScope, in project: Project) -> Bool {
        if case .clip(let id) = scope { return project.edits.clips.contains { $0.id == id } }
        return true
    }
    /// Uses the same scoped inputs as opening, keeping the session's original enclosing clip across tab changes.
    func inside(_ project: Project) -> Project {
        let clipID: String? = if case .clip(let id) = scope { id } else { nil }
        return project.rewriteInputs(scope: rewriteScope, enclosingClipID: clipID)
    }
    /// What this Rewrite's paid voice work is made from (`Project.voiceTakeIdentity`), read with `inside`'s scope and
    /// enclosing clip: plans compare it with the identity they were made from.
    func voiceIdentity(_ project: Project) -> VoiceTakeIdentity {
        let clipID: String? = if case .clip(let id) = scope { id } else { nil }
        return project.voiceTakeIdentity(scope: rewriteScope, enclosingClipID: clipID)
    }
    enum ChangedReason { case scope, ai, revoiceUndone }
    /// R3: "Clip 1 changed", why nothing was applied, Close, and Rewrite Again with the send line.
    func showChanged(reason: ChangedReason = .scope) {
        let words = task.words
        let headline = reason == .revoiceUndone ? "Revoice undone" : reason == .ai ? "AI changed" : words.changed
        let change = reason == .ai ? "You changed the AI" : "You edited \(words.name)"
        // Paid work is named with what keeps it, never beside "no takes were paid for" (design.md R3).
        let paid = paidWorkKept
        let body = reason == .revoiceUndone ? "The earlier revoice is off. Rewrite again to change the recording’s words." :
            "\(change), so these changes may no longer fit. " + (hasPaidWork
            ? "Nothing was applied. \(paid.kept) until you close this" + (reason == .ai ? "." : "; Undo brings \(paid.pronoun) back.")
            : "Nothing was applied, and no takes were paid for.")
        // Rewrite Again discards the set-aside proposal and its takes, so it asks first as ⇧⌘R does.
        let again = PanelAction(id: "rewriteAgain", title: sendAsksFirst ? "Rewrite Again…" : "Rewrite Again") { [weak self] in
            guard let self else { return }
            editor.sendRewriteAgain(self)
        }
        let steps = NextSteps(id: "stale", ask: NextStepAsk(id: "stale", placeholder: NextSteps.askPlaceholder) { [weak self] text in
            self?.askInstead(text)
        })
        task.show(.changed, headline: PanelHeadline(text: headline), cards: [.text(body), .nextSteps(steps)],
                  footer: PanelFooter(note: sendLine, link: PanelAction(id: "closeChanged", title: "Close") { [weak editor] in editor?.closeRewrite() }, primary: again))
        editor.announce(headline + ".")
    }

    /// A failure the panel reports: its copy (`refusal`), and one release log line with its type and case, never its text.
    func reported(_ error: any Error, stage: String) -> String {
        let copy = Self.refusal(error)
        if !copy.isEmpty { logFailure(error, stage: stage) }
        return copy
    }
    /// "rewrite failure stage=takes type=ClipTakePlan.Failure case=tooManyPhrases" through the app logger.
    func logFailure(_ error: any Error, stage: String) {
        guard !FailureDiagnostic.isCancellation(error) else { return }
        let safeStage = switch stage {
        case "plan", "takes", "generation", "voices", "review", "reask", "proposal", "ownWords", "wordingFit", "use": stage
        default: "other"
        }
        let entry = LogEntry(level: .warn, category: FailureContext.rewrite.rawValue, message: "rewrite failure stage=\(safeStage) " + Self.failureKind(error))
        let log = editor.app.log
        Task { await log.write(entry) }
    }
    nonisolated static func failureKind(_ error: any Error) -> String {
        FailureDiagnostic.describe(error)
    }

    nonisolated static func refusal(_ error: any Error) -> String {
        if let error = error as? VoiceConsentError { return error.localizedDescription }
        if let error = error as? VoiceLabSourceAudioError, let reason = error.errorDescription { return reason + " Your edits are saved." }
        if let geometry = error as? VoiceLabGeometryError, let isStart = geometry.takeEdgeIsStart {
            return "This change is too close to the \(isStart ? "start" : "end") of the take to blend in. Re-record this sentence instead."
        }
        switch error {
        case RewriteSessionError.noSourceAudio: return "Find the original video before rewriting speech. Your edits are saved."
        case VoiceLabProjectError.invalidFadeHandles, VoiceLabProjectError.overlappingFades:
            return "This change can't blend beside the proposed cuts. Keep more of the surrounding speech or re-record this sentence. Your edits are saved."
        case VoiceLabProjectError.invalidScope:
            return "This change extends outside the selected scope. Choose a wider scope and try again. Your edits are saved."
        case VoiceLabGeometryError.insertionUnsupported: return "This adds words where you said nothing, and the video has no time for them, so it stays as recorded. Your edits are saved."
        case VoiceLabGeometryError.roomToneUnavailable: return "This take has no half-second pause to copy the room sound from. Clean audio removes background sound from the whole take, so new words can blend in. Clean audio is not available in this build. Re-record this sentence instead."
        case is VoiceLabGeometryError: return "This change can't be placed in this take. Your edits are saved."
        case is VoiceLabLengthBudgetError: return "There isn't enough timed speech to estimate this change. Your edits are saved."
        case VoiceLabWordDiffError.tokenLimit: return VoiceLabPatchBudget.disabledCopy
        case VoiceLabWordDiffError.invalidInput:
            return "The AI's words couldn't be matched to the transcript. Ask again or edit the words. Your edits are saved."
        case is ClipTakePlan.Failure: return ClipTakePlan.copy(error)
        case is RewriteSpeechContextReview.Failure, is VoiceLabSpeechContextPlan.Failure: return RewriteSpeechContextReview.copy(error)
        case let error as VoiceLabError: return voiceLabCopy(error)
        case let error as VoiceLabAudioMathError:
            switch error {
            case .noVoicedAudio: return "This take has no speech to match to the recording's level. Try another take or record it yourself."
            case .insufficientContext: return "This change is too close to the edge of the recording to blend in. Re-record this sentence instead."
            case .invalidInput: return "VoxClip couldn't measure this take's audio. Try another take. Your edits are saved."
            }
        case let error as MicrophoneTakeError:
            switch error {
            case .noSpeech: return "We didn't hear any words in your take. Record it again."
            case .transcriptionUnavailable: return "This Mac can't check your take's words in this language yet. Use a voiced take instead."
            }
        default:
            let message = UserMessages.message(error)
            guard message == UserMessages.generic else { return message }
            if let described = (error as? LocalizedError)?.errorDescription, !described.isEmpty { return described + " Your edits are saved." }
            return "Voice Lab couldn't finish this step. Get a fresh price or ask again. Your edits are saved."
        }
    }
    /// Every `VoiceLabError` the Rewrite can meet, with what to do next (the access cases keep their shared copy).
    nonisolated static func voiceLabCopy(_ error: VoiceLabError) -> String {
        if let message = error.accessMessage { return message }
        switch error {
        case .invalidInput:
            return "ElevenLabs can't take this request as it stands. Get a fresh price; if it fails again, shorten or leave out the longest phrase. Your edits are saved."
        case .consentRequired: return "This price expired or no longer matches the changes. Get a fresh price. Nothing was sent."
        case .speakerMismatch: return "This take doesn't sound like your voice. Try another take or record it yourself."
        case .planUnavailable: return "Your ElevenLabs plan can't make voice takes. Check your plan on elevenlabs.io."
        case .noVoiceSlots: return "Your ElevenLabs account has no free voice slots. Free one on elevenlabs.io, then try again."
        case .missingKey: return "Add your ElevenLabs key in Settings to make takes."
        case .permissionMissing(let permission): return "Allow the \(permission) permission for this ElevenLabs key on elevenlabs.io, then get a fresh price."
        case .unauthorized: return "ElevenLabs rejected the key (401). Your edits are saved."
        case .quotaExceeded: return "Your ElevenLabs credits are used up. Add credit, then get a fresh price."
        case .rateLimited: return "ElevenLabs is busy. Wait a minute, then get a fresh price."
        case .unsupportedModel, .unsupportedEndpoint, .unsupportedFormat:
            return "ElevenLabs doesn't offer this speech model for your voice and language. Choose another model."
        case .malformedResponse, .invalidAudio, .invalidAlignment, .responseTooLarge:
            return "ElevenLabs sent a reply VoxClip couldn't use. Try another take. Your edits are saved."
        case .providerFailure(let status): return "ElevenLabs had a server error (\(status)). Try again in a minute."
        case .network: return "Couldn't reach ElevenLabs. Check your internet connection, then try again."
        case .cancelled: return ""
        case .subscriptionRequired, .featureUnavailable, .voiceAccessDenied, .modelAccessDenied: return error.accessMessage ?? ""
        }
    }
    static func proposalError(_ error: LLMError, provider: String, model: String) -> String {
        error.userMessage(label: provider, model: model, feature: .voiceRewrite) ?? ""
    }
}

enum RewriteSessionError: Error, Equatable {
    /// Placing a voice change needs the video's audio envelope.
    case noSourceAudio
}
