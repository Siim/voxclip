import AppKit
import Foundation
import Observation
import VoxClipCore
import VoxClipMedia

@MainActor @Observable final class AgentChatViewModel {

    enum ReviewTab: Hashable { case chat, changes }
    var reviewTab: ReviewTab = .chat
    /// Where focus goes after a waiting row leaves: the next activity row, or the composer when none remain.
    enum ActivityFocus: Equatable { case row(String), composer }
    private(set) var activityFocus: ActivityFocus?

    enum Steps: String, CaseIterable {
        case show = "Show", hideSuccessful = "Hide successful", hide = "Hide"
    }

    struct Mention {
        let label: String
        let context: AgentTurn.Context
    }

    unowned let editor: EditorModel
    private var sessionStatus: AgentChatSession.Status = .idle
    var status: AgentChatSession.Status {
        if case .unavailable(let refusal) = sessionStatus, provider.flatMap(editor.app.detectedStatus) != refusal { return .idle }
        return sessionStatus
    }
    private(set) var activity = AgentChatActivity.idle() {
        didSet { if oldValue.approvalBanner != activity.approvalBanner { approvalHoldRevision &+= 1 } }
    }
    /// Bumped each time the approval banner changes (#112): a refused Allow's reason lasts until the next change.
    @ObservationIgnored private var approvalHoldRevision = 0
    private(set) var stepAnnouncement: (text: String, priority: NSAccessibilityPriorityLevel)?
    @ObservationIgnored private var workerActivity: [AgentChatActivity.Worker] = []
    @ObservationIgnored private(set) var workerActivityTurnID: String?
    @ObservationIgnored private var announcedActivityStep: String?
    @ObservationIgnored private var effectEditRedo: (turnID: String, from: Project, to: Project)?
    var effectAdjustment: AgentEffectCard?
    var effectFaces: [AskClaudeDetection] = []
    @ObservationIgnored var effectDetectTask: Task<Void, Never>?
    @ObservationIgnored var effectDetectGeneration: UInt64 = 0
    private(set) var retargetedEffectKeys: Set<String> = []
    @ObservationIgnored private lazy var stepLabels: [String: String] = {
        guard let shared = editor.app.shared,
              let data = try? Data(contentsOf: shared.root.appendingPathComponent("fixtures/agent-activity/step-labels.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }()
    private(set) var next: [String] = []
    private(set) var undoConfirmation: AgentTurns.UndoPlan?
    var proposalCursor: ProposalCursor?
    var proposalFocus: ProposalFocus?
    var changeCard: (cursor: ProposalCursor, source: ChangeCardSource)?
    var changeFocusRequest = 0
    var returnChange: ProposalCursor?
    @ObservationIgnored weak var changeOrigin: NSResponder?
    var showingAlternateID: String?
    var reviewDoneOpen = false
    /// The one passing line under the quote of what wasn't sent (#114 C3). A reset about the composer's own aim shows only
    /// while that aim hasn't moved since it was posted; any other line shows until a newer line, a send or a successful
    /// decision replaces it (#114 ZM1, H1).
    var notice: String? {
        guard let line else { return nil }
        if let lineGeneration, lineGeneration != aimGeneration || notedAim != currentAimKey { return nil }
        return line
    }
    private var line: String?
    /// The aim generation a reset was posted at; nil for any other line (#114 ZM1).
    private var lineGeneration: Int?
    private(set) var chosenMode: AgentThread.Mode = .propose
    /// The composer's words are gone, so it aims at the clip, or at the full take when no clip is open (#114 H5).
    static func missingWordsNotice(clip: String?) -> String {
        "The words you pointed at are gone. Aiming at " + (clip == nil ? "the full take." : "the clip.")
    }
    static let markCutNotice = "The marked frame was cut. Mark it again."
    /// While the chat is busy its agent is pinned (#112): the picker and every action that changes the agent wait.
    static let agentRunningReason = "Stop or finish the running requests to change the agent."
    static let pictureUnavailableNotice = "Picture not available for that message, so Claude gets the mark’s position."
    /// A message's marked frame was cut, so it went out with `fallback`: its clip, or the full take. The message may be a
    /// queued one, a steer or the turn's own on a later step or a retry (#114 H1, QM1).
    static func markCutRequestNotice(_ fallback: AgentAim) -> String {
        "A message’s marked frame was cut, so it went out with " + (fallback.clipId == nil ? "the full take." : "its clip.")
    }
    /// What a request with more marks than pictures carried: `pictures` pictures went and `positions` marks went as positions
    /// only (#114 I1).
    static func picturesCappedNotice(pictures: Int, positions: Int) -> String {
        (pictures == 0 ? "No pictures" : pictures == 1 ? "1 picture" : "\(pictures) pictures") + " went with those messages, so Claude gets the "
            + (pictures == 0 ? "" : "other ") + (positions == 1 ? "mark’s position." : "\(positions) marks’ positions.")
    }
    /// The composer's effective aim: the project, the scope it resolves to (a clip, or nil for Full Take) and the aim. A mark
    /// is the same mark wherever its source frame is placed now (#114 D3, YM1, H2).
    private struct AimKey: Equatable {
        let project: String
        let scope: String?
        let aim: AgentAim

        static func == (lhs: AimKey, rhs: AimKey) -> Bool {
            lhs.project == rhs.project && lhs.scope == rhs.scope && (lhs.aim.isSameMark(rhs.aim) || lhs.aim == rhs.aim)
        }
    }
    /// Goes up each time the composer's effective aim changes: another aim, scope or project. It never goes down, so a reset
    /// whose aim moved on never shows again (#114 ZM1, H2).
    private var aimGeneration = 0
    /// The effective aim the generation was last moved on for.
    private var notedAim: AimKey?
    /// The composer's effective aim now. The scope is the project's, so a reset posted in the same update as a scope change
    /// is about the new scope.
    private var currentAimKey: AimKey {
        let scope = editor.project.edits.activeClipId
        return AimKey(project: editor.project.id, scope: scope, aim: aim ?? .clip(scope))
    }

    /// Moves the aim generation on when the effective aim isn't the one last noted. Called wherever the aim, the scope or
    /// the project can change; the same mark placed again is the same aim (#114 ZM1, YM1).
    private func noteAim() {
        let key = currentAimKey
        guard key != notedAim else { return }
        notedAim = key
        aimGeneration += 1
    }

    /// The one passing line beside the quote: an error, a refusal, a fallback or a notice about a request that went out. A
    /// new line replaces it; a successful decision or a new send removes it, and the quote stays (#114 C3, XT1, XT2, H1).
    func postNotice(_ text: String) {
        line = text
        lineGeneration = nil
    }

    /// Undo or Redo restored the edits but couldn't fit the chat from then (r17 R4). The passing line says so, and a later
    /// send or successful decision clears it like any other line (r18 S7). It is spoken, and while the chat is hidden the
    /// stage shows it too (r19 W5).
    func restoreDidNotFit(_ text: String) {
        postNotice(text)
        editor.announce(text)
    }

    /// The passing line while it says a restore couldn't fit (r19 W5). The stage shows it while the chat is hidden, and the
    /// chat's next send, decision or line clears it in both places.
    var restoreNotice: String? { notice == EditorModel.restoreRoomNotice ? notice : nil }

    /// A reset about the composer's own aim: its words are gone or its marked frame was cut. The aim has fallen back first,
    /// so the reset belongs to the aim as it is now, and it shows until that aim moves on (#114 ZM1, YW1).
    private func postReset(_ text: String) {
        noteAim()
        line = text
        lineGeneration = aimGeneration
    }

    /// Clears the passing line after a decision or at a new send; the quote stays (#114 C3, D3).
    private func clearNotice() {
        line = nil
        lineGeneration = nil
    }

    /// A request went out with a mark whose picture couldn't be taken, so Claude gets its position (ADR-R48, #114 I4).
    func pictureUnavailable(_ mark: AgentAim) {
        postNotice(Self.pictureUnavailableNotice)
    }

    /// A decision made outside the turn's own Keep and Undo, such as Keep, Dismiss or Undo on a chat clip wherever it is made,
    /// Keep All and Export or a mode change: the passing line from before it goes when it succeeds, and a reset its own edit
    /// posts stays. The quote stays (#114 I5, J4, YW1).
    @discardableResult func decide(_ decision: () -> Bool) -> Bool {
        let before = (line, lineGeneration)
        clearNotice()
        if decision() { return true }
        if line == nil { (line, lineGeneration) = before }
        return false
    }

    var aim: AgentAim? { didSet { noteAim() } }
    var currentAim: AgentAim { aim ?? .clip(editor.renderedActiveClipID) }
    let frameMarks = FrameMarkComposer()

    var markSendNote: String? {
        guard currentAim.kind == .mark, let provider = shownProvider, let shared = editor.app.shared,
              let id = ConnectorID(rawValue: provider.id), let catalogue = try? LLMCatalog(shared: shared) else { return nil }
        guard catalogue.supportsImages(for: id) else { return "On send: only the mark’s time and coordinates go to this connector." }
        return "On send: one small marked frame goes to this connector if it accepts images. Otherwise, only the time and coordinates go."
    }

    func clearAim() { aim = nil }

    func undoMark() {
        if let entry = frameMarks.undo(current: aim) { aim = entry.previous }
        else if aim?.kind == .mark { aim = nil } // A mark restored from a saved turn has no earlier aim here.
    }

    /// What the viewer shows when a restored mark goes out: the project of the composition it has installed (nil when that
    /// isn't known), whether it is paused, and whether it shows the After state rather than Before.
    struct MarkViewer {
        var project: Project?
        var paused: Bool
        var showsAfter: Bool
    }

    /// A restored mark placed on the viewer's installed composition: the mark with the edited time its label says, and the
    /// rendered time, after the clip's speed, where that same composition shows its source frame. Only the paused viewer
    /// showing the mark's clip in its After state takes the picture again (ADR-R48), through the same pipeline and look as
    /// the first capture; otherwise nil, and the mark goes as text.
    static func viewerPlacement(_ aim: AgentAim, viewer: MarkViewer) -> (aim: AgentAim, rendered: Double)? {
        guard viewer.paused, viewer.showsAfter, let shown = viewer.project, aim.clipId == shown.edits.activeClipId,
              let placed = aim.resolvingMark(in: shown), let time = aim.markFrameTime(in: shown) else { return nil }
        return (placed, time.rendered)
    }

    /// The JPEG for a mark at Send: the drawn mark's own, or for a restored mark the paused viewer's frame when it shows the
    /// mark's clip in its After state (ADR-R48). Otherwise Claude gets the mark's time and coordinates, and the composer
    /// says so. A restored mark never reads its recording file directly: that frame would skip the clip's crop, blur and look.
    func markedImage(_ aim: AgentAim) async -> LLMImage? {
        let viewer = MarkViewer(project: editor.viewerProject, paused: editor.nativePreview?.isPlaying == false,
                                showsAfter: editor.viewerShowsAfter)
        let shown = Self.viewerPlacement(aim, viewer: viewer)
        let recapture = shown.flatMap { editor.nativePreview?.stillCapture(at: $0.rendered) }
        // A mark whose frame was cut gets no picture; the session sends it as the clip aim and says so.
        guard let placed = shown?.aim ?? aim.resolvingMark(in: editor.project) else { return nil }
        // The session says when a picture couldn't be taken, once the request goes out (#114 I4).
        return await frameMarks.image(for: placed, recapture: recapture)
    }
    var draftSelection: NSRange?
    private(set) var timeInsertionRevision = 0
    var draft = "" {
        didSet {
            guard draft != oldValue else { return }
            // Emptied once, whatever the creator writes next is theirs (review 3c).
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draftIsNotCreators = false }
            let previous = highlightedStyleKit(in: oldValue)?.id
            skillIndex = 0
            styleKitIndex = 0
            mentionsDismissed = false
            if !draft.hasPrefix("/") { skillsDismissed = false }
            if draft.hasPrefix("/"), !oldValue.hasPrefix("/") { skillLibrary = loadSkills() }
            if let kit = highlightedStyleKit, kit.id != previous { announceStyleKit(kit) }
        }
    }
    private var skillLibrary = SkillLibrary(shipped: [:], creator: [:])
    private var skillsDismissed = false
    private var skillIndex = 0
    private var styleKitIndex = 0
    private var mentionsDismissed = false
    private(set) var chosenSkill: ResolvedSkill?
    private(set) var skillDraftTurn: String?
    private(set) var skillDraftError: String?
    private(set) var skillDraftQuote: AgentSkillDraft.Prepared?
    private(set) var skillDraftBusy = false
    @ObservationIgnored private var skillDraftTask: Task<Void, Never>?
    @ObservationIgnored private(set) var paidSkillDraft: Task<Void, Never>?
    private(set) var chosenStyleKit: StyleKit?
    private(set) var attachments: [AgentTurn.Context] = []
    @ObservationIgnored private var selectionAttachments: [AgentTurn.Context] = []
    @ObservationIgnored private var pendingDraft: (sequence: UInt64, text: String, selection: NSRange?, selected: [AgentTurn.Context],
                                                   notCreators: Bool)?
    /// The composer holds words the creator didn't write (review 3c): a request an answer button, a chip or the app sent that
    /// came back here, refused or by Edit. A send from it isn't the creator's (`writtenByCreator`) until the composer has been
    /// emptied once; text added to it doesn't change that. Memory only.
    private(set) var draftIsNotCreators = false
    private(set) var focusRevision = 0
    private(set) var modeMenuRevision = 0
    @ObservationIgnored private var consumedModeMenuRevision = 0
    private(set) var selectedProviderID: String?
    /// Whether the session is busy, and the binding it pinned for this busy period (#112). Mirrored from the session on each
    /// change, so the picker and labels follow it.
    private(set) var busy = false
    private(set) var pinnedBinding: AgentChatBinding?
    private var sending = 0
    private var closed = false
    private var allowedTopUps: [String: Decimal] = [:]
    @ObservationIgnored lazy var paidVersions = PaidVersionService(chat: self)
    /// The offer whose paid version is being generated or placed from the change card: the one "purchase in flight" state.
    /// Undo, Redo, Revert, Stop and every leave (Close Project, a switch, the window's close, Quit) read it.
    var generatingOfferID: String?

    func authorizeVersion(_ id: String, extra: Decimal?) {
        allowedTopUps[id] = extra
    }

    @discardableResult func saveVersion(_ project: Project, name: String) -> Bool {
        guard !closed, project.id == editor.project.id else { return false }
        if project != editor.project {
            editor.rememberAgentPreviewScopes(in: project)
            guard editor.replace(project, name: name, joinsEarlierUndo: true, fromAgentChat: true) != nil else { return false }
        }
        if editor.document.fileURL != nil { editor.document.autosave(withImplicitCancellability: false) { _ in } }
        return true
    }
    private var musicOffer: AgentTurn.Offer?
    private(set) var hasMusicKey: Bool?
    /// The chat's one session (#112): made when the chat attaches and never replaced, only closed with the chat.
    @ObservationIgnored private var session: AgentChatSession?
    @ObservationIgnored private var syncedSessionProjectRevision: UInt64 = 0
    /// The project the session and the editor last agreed on (r24 D1): a session change measured against it that touches
    /// only the waiting rows goes onto the editor's latest project as those rows.
    @ObservationIgnored private var syncedSessionBase: Project?
    /// Set while a refused change's waiting rows go onto the editor (r24 D1): the editor's own sync then leaves the
    /// session's copy, so the rest of the change stays pending.
    @ObservationIgnored private var keepsPendingSessionChange = false
    #if DEBUG
    /// Test seam: the attached session, so a test can stand in for one of its callbacks (#114 NM3).
    var sessionForTesting: AgentChatSession? { session }
    /// Test seam: the chat as it is without a session, as an install missing its shared resources leaves it (r25 E6).
    func detachSessionForTesting() { session?.close(); session = nil }
    /// Test seam: requests the session handed back, as its change callback passes them to the quote (#112).
    func quoteForTesting(_ items: [AgentChatSession.RefusedRequest]) { addToQuote(items) }
    #endif

    init(editor: EditorModel) {
        self.editor = editor
        learningProject = editor.project.id
        editor.app.registerChat(self, project: learningProject)
        attachSession()
        lastWriteReason = editor.chatWriteReason
        editor.chatObservesWritability = { [weak self] in self?.writabilityChanged() }
    }

    /// Why the chat can't write its project now, or nil (r25 E1).
    var writeReason: String? { editor.chatWriteReason }
    /// Allow on the spending banner starts what it releases, so it waits while the project can't be written (r25 E1).
    var allowReason: String? { writeReason }

    /// What `EditorModel.chatWriteReason` said last (r25 E1).
    @ObservationIgnored private var lastWriteReason: String?
    static let stoppedRecordingMissing = "Stopped: the recording is missing."
    static let stoppedReadOnly = "Stopped: this project can't be changed."
    private static let pauseLines: Set<String> = [stoppedRecordingMissing, stoppedReadOnly]

    /// A project the chat can't write pauses the chat (r25 E1). Work in flight stops at once, as Stop does, and waiting work
    /// goes behind Run on; nothing starts again until the project can be written, when the stop line clears and Run on
    /// works.
    func writabilityChanged() {
        guard !closed else { return }
        let reason = editor.chatWriteReason
        guard reason != lastWriteReason else { return }
        lastWriteReason = reason
        if reason == EditorModel.chatLeavingReason || reason == EditorModel.chatSwitchReason || reason == EditorModel.chatCheckingReason {
            // A close, a project switch or a first check of a source holds new work but stops nothing at once: one the
            // creator cancels or the app refuses carries on, a close that goes ahead closes the chat, which stops it then,
            // and a check that fails becomes the missing recording's pause (r26 F5).
        } else if let reason {
            let stopped = reason == EditorModel.chatRecordingMissingReason ? Self.stoppedRecordingMissing : Self.stoppedReadOnly
            if session?.pauseForUnwritable() == true { postNotice(stopped) }
        } else if let notice, Self.pauseLines.contains(notice) {
            clearNotice()
        }
        refreshActivity()
    }

    @ObservationIgnored private let learningProject: String

    /// Spending approval for a learning or a skill draft (#112): whether the thread allowed the binding it really sends to.
    func keyApproved(_ binding: AgentChatBinding?) -> Bool {
        guard let binding else { return false }
        return session?.isApproved(binding) == true
    }

    /// Whether the thread approved this priced request's own binding; the Core checks it again when it sends.
    func keyApproved(_ prepared: AgentSkillDraft.Prepared) -> Bool { prepared.keyApproved(in: session) }

    /// The binding a learning or a skill draft from a turn on `id` and `model` sends to (#112): the connector it goes
    /// through (`requestConnector(for:)`) with that turn's model, never just the model the chat shows. Nil when that
    /// connector isn't the chat's, so it asks for approval.
    func requestBinding(for id: String, model: String) -> AgentChatBinding? {
        guard var binding = gateBinding, binding.connectorID.rawValue == id else { return nil }
        binding.model = model
        binding.estimatedUSD = Self.estimate(model: model)
        return binding
    }

    /// What a priced action can do with the binding it really sends to (#112): exactly one of these.
    enum PricedBinding: Equatable {
        /// Free to send, or already allowed in this thread: the price can be shown.
        case ready(AgentChatBinding)
        /// Key-billed and not yet allowed: the action's own row offers Allow for this exact binding first.
        case needsApproval(AgentChatBinding)
        /// The connector or its sign-in can't be used now; the reason names it and what to do.
        case unavailable(String)
    }

    /// The one lookup for a learning or a skill draft from a turn on `id` and `model` (#112). The binding is that turn's own:
    /// the chat's agent with that model when it is the same connector, or that connector's own settings otherwise.
    func pricedBinding(for id: String, model: String) -> PricedBinding {
        _ = pricedRevision
        guard let connector = ConnectorID(rawValue: id), let provider = editor.app.providers.first(where: { $0.id == id }) else {
            return .unavailable("\(Self.connectorName(id)) · \(model) isn’t available now.")
        }
        let shown = editor.app.effectiveModel(for: provider) == model ? editor.app.harnessModelName(provider) : model
        let binding = requestBinding(for: id, model: model) ?? AgentChatBinding(
            connectorID: connector, model: model, cliPath: editor.app.string("llm.cliPath.\(provider.id)"),
            baseURL: editor.app.connectorEndpoint(provider).baseURL,
            effort: provider.decisionEffort ?? .high, estimatedUSD: Self.estimate(model: model), billing: billing(provider), defaultMode: mode)
        switch connector {
        case .ollama, .lmstudio, .appleFoundation: return .ready(binding)
        case .claudeCode, .codex:
            guard let signIn = cliSignIn(of: binding) else {
                return .unavailable("Select \(provider.choiceName) · \(shown) in the chat to check how it’s signed in.")
            }
            if signIn != .apiKey { return .ready(binding) }
        default: break
        }
        return keyApproved(binding) ? .ready(binding) : .needsApproval(binding)
    }

    /// How a CLI binding is signed in (#112): the newest, on `BillingRecency`, of what the app's probe of its own connector
    /// and CLI path found, what the chat's latest check of that connector and path found, and a priced prepare that found
    /// this exact binding billed to a key. The agent label, a priced row's Allow and a learning's Approve all read this one
    /// answer. Nil when the newest of them couldn't tell, or nothing has looked yet.
    func cliSignIn(of binding: AgentChatBinding) -> CLISignIn? {
        let path = binding.connectorID.rawValue + ":" + binding.cliPath
        var newest = (sequence: editor.app.cliProbeRecency[path] ?? 0,
                      signIn: editor.app.knownCLIAuthMethods[path].flatMap(CLISignIn.init(rawValue:)))
        if let check = session?.checkedBilling(connector: binding.connectorID, cliPath: binding.cliPath),
           check.sequence > newest.sequence {
            newest = (check.sequence, check.signIn)
        }
        if let found = session?.needsApprovalRecency(binding.key), found > newest.sequence { newest = (found, .apiKey) }
        return newest.signIn
    }

    /// A priced row's Allow as the row showed it (#112): the exact binding, and the session it was shown for.
    struct PricedOffer: Equatable {
        let id: String
        let model: String
        let binding: AgentChatBinding
        let session: ObjectIdentifier?
    }

    /// The Allow a priced row shows now, or nil when its binding needs none.
    func pricedOffer(for id: String, model: String) -> PricedOffer? {
        guard case .needsApproval(let binding) = pricedBinding(for: id, model: model) else { return nil }
        return PricedOffer(id: id, model: model, binding: binding, session: session.map(ObjectIdentifier.init))
    }

    /// A skill draft's Allow (#112): only where the draft could follow, a finished turn on a known connector with the skill
    /// library there.
    func skillDraftOffer(for turn: AgentTurn) -> PricedOffer? {
        guard AgentSkillDraft.canDraft(turn), ConnectorID(rawValue: turn.connector) != nil, editor.app.shared != nil else { return nil }
        return pricedOffer(for: turn.connector, model: turn.model)
    }

    /// Bumped whenever a priced row must look again (#112).
    private(set) var pricedRevision = 0

    /// A priced prepare found `binding` billed to a key this thread hasn't allowed (#112): its row then offers Allow for it,
    /// whatever an older probe said.
    func noteNeedsApproval(_ binding: AgentChatBinding?) {
        guard let binding, let session else { return }
        session.noteNeedsApproval(binding)
        pricedRevision &+= 1
    }

    /// The name a binding's Allow and reasons use: its connector and model.
    func pricedLabel(for id: String, model: String) -> String {
        guard let provider = editor.app.providers.first(where: { $0.id == id }) else { return "\(Self.connectorName(id)) · \(model)" }
        let shown = editor.app.effectiveModel(for: provider) == model ? editor.app.harnessModelName(provider) : model
        return "\(provider.choiceName) · \(shown)"
    }

    private static func connectorName(_ id: String) -> String {
        switch ConnectorID(rawValue: id) {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .ollama: "Ollama"
        case .lmstudio: "LM Studio"
        default: id
        }
    }

    /// The inline Allow on a priced action's own row (#112): it grants exactly the binding the row showed. At the click it
    /// looks again only to compare: when the session or the binding's key changed since, it grants nothing and the row shows
    /// what it needs now. When the banner held the thread for the same binding and the agent changed since, the hold ends as
    /// Not Now ends it and the reason shows on the row.
    @discardableResult
    func allowPriced(_ offer: PricedOffer, row: String) -> Bool {
        defer { pricedRevision &+= 1 }
        // The same write reason as the priced confirmation: nothing is granted while the project can't be written (KK5).
        guard writeReason == nil else { return false }
        guard let session, ObjectIdentifier(session) == offer.session,
              case .needsApproval(let now) = pricedBinding(for: offer.id, model: offer.model), now.key == offer.binding.key else { return false }
        let refusal = session.allow(offer.binding)
        // The banner as the Allow left it, so the next change of it is counted from here.
        refreshActivity()
        allowRefusals[row] = refusal.map { AllowRefusal(key: offer.binding.key, holdRevision: approvalHoldRevision, reason: $0) }
        return true
    }

    /// Why a row's Allow ended the banner's hold instead of releasing it (#112): the binding it granted and the banner's
    /// revision as the refusal left it.
    struct AllowRefusal: Equatable {
        let key: String
        let holdRevision: Int
        let reason: String
    }

    /// Each refused Allow, by the row that was clicked (#112): a turn's skill draft row by turn ID, a learning line by its ID.
    private(set) var allowRefusals: [String: AllowRefusal] = [:]

    /// The row's next priced step starts, so its refused Allow's reason has been read (#112).
    func clearAllowRefusal(row: String) {
        guard allowRefusals.removeValue(forKey: row) != nil else { return }
        pricedRevision &+= 1
    }

    /// Why the Allow on `row`, for `id` and `model`, ended the banner's hold instead of releasing it, or nil (#112). Only the
    /// clicked row shows it, and only until the banner next changes (then for good) and while that row's binding is as the
    /// refusal left it.
    func allowRefusalReason(row: String, for id: String, model: String) -> String? {
        guard let refused = allowRefusals[row], refused.holdRevision == approvalHoldRevision else { return nil }
        switch pricedBinding(for: id, model: model) {
        case .ready(let binding), .needsApproval(let binding): return binding.key == refused.key ? refused.reason : nil
        case .unavailable: return nil
        }
    }

    /// The model an approval banner names: the one its binding runs (#112), whatever the picker says now.
    func modelName(of approval: AgentChatApproval) -> String {
        guard let provider = editor.app.providers.first(where: { $0.id == approval.connector.rawValue }),
              editor.app.effectiveModel(for: provider) == approval.model else { return approval.model }
        return editor.app.harnessModelName(provider)
    }

    /// The connector a learning or a skill draft on `id` sends through: the pinned one while busy, Settings' while idle, so
    /// it is the binding its approval was checked for.
    func requestConnector(for id: String) -> any LLMConnector {
        if busy, pinnedBinding?.connectorID.rawValue == id, let pinned = session?.pinnedConnector { return pinned }
        return editor.app.connector(id)
    }

    func learning(for turn: AgentTurn) -> Learning? {
        guard turn.kind == .agent, let learning = editor.app.learnings.learning(project: editor.project.id, turn: turn.id) else { return nil }
        if learning.state == .declined && !editor.app.learnings.declinedHere.contains(learning.id) { return nil }
        return learning
    }

    func reviewLearning(_ learning: Learning) {
        editor.app.learnings.review(learning.id)
        showSkillSettings()
    }

    var turns: [AgentTurn] { _ = editor.projectRevision; return (editor.project.agentThread?.turns ?? []).filter { $0.state != .queued } }
    var persistedQueuedTurns: [AgentTurn] { _ = editor.projectRevision; return (editor.project.agentThread?.turns ?? []).filter { $0.state == .queued } }
    /// The one inline spending-approval banner, derived from the session's state (#112).
    var approvalBanner: AgentChatApproval? { hasLiveSession ? activity.approvalBanner : nil }
    /// The approval waiting work needs; Not Now ends the hold, so it is always the banner's (#112).
    var neededApproval: AgentChatApproval? { hasLiveSession ? activity.neededApproval : nil }
    var hasLiveSession: Bool { session != nil }
    var needsResumeQueued: Bool { session?.needsResume ?? !persistedQueuedTurns.isEmpty }
    var mode: AgentThread.Mode { editor.project.agentThread?.mode ?? chosenMode }
    var isRunning: Bool {
        if let session, session.isRunning { return true }
        if case .running = status { return true }
        return sending > 0 && !status.isApprovalRequired
    }
    /// The composer's Stop is there whenever the chat is busy (#112). A question ends its turn, so it keeps nothing busy.
    var stopAvailable: Bool { isRunning || busy || generatingOfferID != nil }
    /// A turn can still publish: it is running or being checked before it starts. Every decision on the project (Keep,
    /// Undo, choosing a version, Redo, effects, offers, settings, export) waits for it. A question ends its turn, so it
    /// blocks nothing (#114 round 8). A paid version still generating publishes too: it needs its change to land on.
    var turnCanPublish: Bool { isRunning || generatingOfferID != nil }
    static let paidVersionReason = "Wait for the paid version to finish."

    /// The one decision guard (#114, #112): why a decision waits for a turn that can still publish, “Stop the running turn
    /// to …”. With `over`, only a running or checked request that could publish over that change's clips holds it, so a card
    /// acts on its own change while other clips' turns run (#110 under #112). A paid version never holds a card: its receipt
    /// finds its offer by ID, withdrawn or not. Nil when nothing holds it.
    func publishReason(to action: String, over change: ProposalCursor? = nil) -> String? {
        guard isRunning else { return change == nil && turnCanPublish ? Self.paidVersionReason : nil }
        if let change, let session, !session.mayPublishOver(turnID: change.turnID, changeID: change.changeID) { return nil }
        return "Stop the running turn to \(action)."
    }

    /// The aims of the requests the session is checking or working on, queued or resumed, on every clip, so a card's
    /// “Revising…” follows the requests actually going out, not the last saved turn (#114 Z11, R8; #112).
    private(set) var workingAims: [AgentAim] = []
    /// The question cards already said aloud (#114 W4).
    @ObservationIgnored private var announcedQuestions: Set<AgentChatSession.TurnKey> = []
    /// Set while a session update is handled (r18 V5). A project sync nested in it, such as the editor's replace calling
    /// `syncProject`, still refreshes the cards but leaves the question to the update's end, after its quote.
    @ObservationIgnored private var holdsQuestionSpeech = 0
    /// The turns a run owns right now: a restored snapshot keeps only these running (#114 round 7, #112).
    var runningTurnIDs: Set<String> { session?.liveTurnIDs(in: .running) ?? [] }
    /// The saved rows of the requests the chat holds queued or held, in its order; nil without a session (#112).
    var queuedTurnIDs: [String]? { session?.queuedTurnIDs }

    /// The question a turn ended with in this chat, if any: the card under that turn shows it, disabled once a later turn on
    /// its scope came after it. The project decides: only a copy of the turn that ended with the question has a card (#114
    /// W5, #112).
    func questionCard(for turn: AgentTurn) -> AgentChatActivity.OpenQuestion? { session?.askedCard(for: turn) }

    /// A stopped answer waits behind Run on, holding its card (#112).
    static let answerHeldReason = "Your answer waits behind Run on. Run on, or remove it to answer again."

    /// The one rule for answering a question card (#114 round 9, #112). It answers while its question is open, nothing
    /// running, checking, promoted, queued or held is on its scope, and the chat can send. Another clip running leaves it
    /// open. The transcript, the review inbox and its count all read this, so a second answer can't go out, even after an
    /// Undo restores a snapshot without the running answer's row (r17 R5). While the card's own answer runs, the card stays
    /// closed and names where that answer works, even after a steer moved it to another clip (r21 A3).
    func questionReason(for card: AgentChatActivity.OpenQuestion) -> String? {
        // While the card's own answer runs, the card names where it works, even once that answer's row closed the question
        // (r22 B5); when the answer ends, the closed reason takes over. It is read from the observed activity, so the card
        // redraws when the answer finishes, stops or is refused (r23 C3). A closed chat names nothing.
        if !closed, let answering = activity.answeringScopes[card.turn] { return workingReason(answering, card: card) }
        guard openQuestions.contains(where: { $0.turn == card.turn }) else { return "A later request came after this question." }
        if let disabledReason { return disabledReason }
        if let session, session.isAnswerWaiting(for: card.turn), session.needsResume { return Self.answerHeldReason }
        // The reason names the request running, which can be the full take's or another clip's (r18 RULEHOLES5).
        if let running = session?.runningScope(overlapping: card.scope) { return workingReason(running, card: card) }
        if session?.hasWaitingRequests(in: card.scope) == true {
            return card.scope.clipID == nil ? "A message is waiting to go out." : "A message for this clip is waiting to go out."
        }
        return nil
    }

    private func workingReason(_ running: AgentChatScope, card: AgentChatActivity.OpenQuestion) -> String {
        if running.clipID == nil { return "Claude is working on the full take." }
        return running == card.scope ? "Claude is working on this clip." : "Claude is working on \(scopeLabel(running))."
    }

    /// Whether the transcript shows `turn` open rather than folded into its history line (r17 R8): the last turn, one that
    /// still needs the creator (pending, proposed clips or effects, a failed step, an offer), and one whose question is
    /// still open, so its card stays in sight while another clip's turn runs after it. Closed cards may fold.
    func transcriptShowsOpen(_ turn: AgentTurn) -> Bool {
        turn.id == changeCard?.cursor.turnID || turn.id == returnChange?.turnID || turn.id == turns.last?.id || turn.isPending || turn.proposedClips?.isEmpty == false || !effectCards(for: turn).isEmpty
            || turn.steps.contains { !$0.ok } || turn.offers.contains { $0.state == .offered }
            || openQuestions.contains { $0.turn == AgentChatSession.TurnKey(turn) }
    }

    /// The questions the creator can answer now, in clip-tab order (#114 V7, #112).
    var answerableQuestions: [AgentChatActivity.OpenQuestion] { openQuestions.filter { questionReason(for: $0) == nil } }

    func elapsedTime(at time: Date = Date()) -> TimeInterval {
        activity.startedAt.map { max(0, (activity.endedAt ?? time).timeIntervalSince($0)) } ?? 0
    }

    func label(for step: AgentChatActivity.Step) -> String {
        let label = stepLabels[step.labelKey] ?? "Working"
        let clips = editor.project.edits.clips
        let target = step.targetClipID.flatMap { id -> String? in
            guard let clip = clips.first(where: { $0.id == id }) else { return nil }
            return clip.title.flatMap { $0.isEmpty ? nil : $0 } ?? editor.clipNumber(id).map { "Clip \($0)" }
        } ?? "the edit"
        return label.replacingOccurrences(of: "{target}", with: target)
    }

    var currentStepLabel: String? { activity.activeStep.map { label(for: $0) } }

    var foldedActivitySummary: String? {
        let steps = activity.finishedSteps
        guard !steps.isEmpty else { return nil }
        return Self.stepSummary(steps.count, seconds: Int(elapsedTime()))
    }

    func workerLabel(_ worker: AgentChatActivity.Worker) -> String {
        "Clip \(editor.clipNumber(worker.id) ?? worker.clipNumber)"
    }

    func updateWorkerActivity(_ workers: [AgentChatActivity.Worker]) {
        let previous = workerActivity
        if previous.isEmpty, !workers.isEmpty { workerActivityTurnID = activity.turnID }
        workerActivity = workers
        refreshActivity()
        for worker in workers {
            let row = workerRow(worker, at: worker.startedAt)
            if let old = previous.first(where: { $0.id == worker.id }), workerRow(old, at: old.startedAt).announcement == row.announcement { continue }
            editor.announce(row.announcement, priority: .low)
        }
    }

    private func refreshActivity() {
        let snapshot = session?.activity(withWorkers: workerActivity) ?? .idle(workers: workerActivity)
        if activity != snapshot { activity = snapshot }
        editor.recordDecisionChange()
        let aims = session?.workingAims ?? []
        if workingAims != aims { workingAims = aims }
        let nowBusy = session?.isBusy ?? false
        if busy != nowBusy { busy = nowBusy }
        let pinned = nowBusy ? session?.binding : nil
        if pinnedBinding != pinned { pinnedBinding = pinned }
        guard let turnID = snapshot.turnID, let step = snapshot.activeStep, let label = currentStepLabel else { return }
        let key = "\(turnID):\(step.ordinal)"
        guard announcedActivityStep != key else { return }
        announcedActivityStep = key
        let priority = NSAccessibilityPriorityLevel.low
        stepAnnouncement = (label, priority)
        editor.announce(label, priority: priority)
    }
    var pendingCount: Int { turns.filter(\.isPending).count }
    var steps: Steps {
        get { Steps(rawValue: editor.app.string("ui.chat.steps")) ?? .hideSuccessful }
        set { editor.app.set("ui.chat.steps", .string(newValue.rawValue)) }
    }

    var provider: ProviderChoice? {
        let id = selectedProviderID ?? editor.app.string("llm.connector")
        return editor.app.providers.first { $0.id == id }
    }

    var endpoint: AppModel.ConnectorEndpoint? { provider.map(editor.app.connectorEndpoint) }

    var providers: [ProviderChoice] { editor.app.providers.filter(Self.supports) }

    /// The binding the app shows and gates on (#112), its one owner: the session's pinned binding while busy, the provider's
    /// while idle. Labels, billing, the queue header, approval for learnings and skill drafts, and the composer's gates read it.
    var gateBinding: AgentChatBinding? {
        if busy { return pinnedBinding }
        guard case .success(let (binding, _)) = currentBinding() else { return nil }
        return binding
    }

    /// The agent the chat shows (#112): while busy, the one its session pinned; while idle, the provider's.
    var shownProvider: ProviderChoice? {
        guard busy, let pinned = pinnedBinding else { return provider }
        return editor.app.providers.first { $0.id == pinned.connectorID.rawValue }
    }

    /// The agent picker's label, with the billing of the binding the chat shows: what the last check of that binding found,
    /// or the app's probe before one (#112).
    var agentLabel: String {
        guard let shown = shownProvider else { return "No agent chosen" }
        return "\(shown.choiceName) · \(shownBilling(shown))"
    }

    /// The billing the agent label shows (#112): the binding the chat shows (the pinned one while busy) as `cliSignIn(of:)`
    /// classifies it, the same answer its priced rows and learnings read; the pinned binding's own check counts by recency
    /// like any other. Billing never changes what the gates compare.
    private func shownBilling(_ shown: ProviderChoice) -> String {
        let pinned = busy ? session?.binding ?? pinnedBinding : nil
        if let binding = pinned ?? gateBinding, binding.connectorID.rawValue == shown.id {
            if binding.connectorID == .claudeCode || binding.connectorID == .codex {
                return AgentChatBinding.billingLabel(binding.connectorID, signIn: cliSignIn(of: binding))
            }
            if let pinned {
                return session?.checkedBilling(connector: pinned.connectorID, cliPath: pinned.cliPath)?.label ?? pinned.billing
            }
        } else if let pinned {
            return pinned.billing
        }
        return billing(shown)
    }

    /// Why the agent can't change now (#112): the picker and the fix actions that change the agent wait while the chat is
    /// busy. Held work (waiting for approval or for Run on) doesn't lock them.
    var agentChangeReason: String? {
        busy ? Self.agentRunningReason : nil
    }

    /// The binding the chat would start on now, or why it can't (#112): no agent chosen, one chat doesn't support, or a
    /// local server on another machine. Read by the session only at its idle → busy edge.
    func currentBinding() -> Result<(AgentChatBinding, ProviderChoice), ProvisionRefusal> {
        guard let provider else { return .failure(.init(reason: Self.noAgentReason)) }
        guard Self.supports(provider), let id = ConnectorID(rawValue: provider.id) else {
            return .failure(.init(reason: unsupportedReason(provider)))
        }
        if let reason = localChatReason(provider) { return .failure(.init(reason: reason)) }
        let endpoint = editor.app.connectorEndpoint(provider)
        let model = endpoint.model
        let binding = AgentChatBinding(connectorID: id, model: model, cliPath: endpoint.cliPath, baseURL: endpoint.baseURL,
                                       effort: provider.decisionEffort ?? .high, estimatedUSD: Self.estimate(model: model), billing: billing(provider),
                                       defaultMode: mode)
        return .success((binding, provider))
    }

    struct ProvisionRefusal: Error { let reason: String }

    /// The per-reply estimate a binding on `model` carries.
    static func estimate(model: String) -> ClosedRange<Decimal>? {
        model == "claude-sonnet-5-5" ? (Decimal(2) / 100)...(Decimal(6) / 100) : nil
    }

    /// The session's provider (#112).
    private func provision() -> AgentChatProvision {
        switch currentBinding() {
        case .failure(let refusal): return .refused(refusal.reason)
        case .success(let (binding, provider)): return .bound(binding, editor.app.connector(provider.id))
        }
    }

    static let noAgentReason = "Choose an AI in Settings › AI to chat. Start from a recording, the panels and Export work without one."

    private func unsupportedReason(_ provider: ProviderChoice) -> String {
        "Choose a chat connector in Settings › AI. Find Clips still uses \(editor.app.harnessModelName(provider))."
    }
    var placeholder: String {
        switch currentAim.kind {
        case .moment: return "Ask about this moment…"
        case .mark: return "Ask about this mark…"
        case .range: return "Ask about this range…"
        case .words: return "Say this more simply…"
        case .change: return "Ask about this change…"
        case .clip: break
        }
        if isRunning { return "Queue a follow-up…" }
        return turns.isEmpty ? "Tell VoxClip what to make…" : "Tell VoxClip what to change…"
    }
    var draftReason: String? {
        if let disabledReason { return disabledReason }
        if skillPickerOpen { return "Choose a skill or enter a message." }
        return chosenSkill == nil && chosenStyleKit == nil && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a message to send." : nil
    }

    private var skillQuery: String? {
        draft.hasPrefix("/") && !draft.contains(where: \.isNewline) ? String(draft.dropFirst()) : nil
    }
    var skillPickerOpen: Bool { skillQuery != nil && !skillsDismissed }
    var skillMatches: [SkillLibrary.Entry] { skillPickerOpen ? skillLibrary.matching(skillQuery ?? "") : [] }
    private var enabledSkills: [SkillLibrary.Entry] {
        let matches = skillMatches.filter { $0.resolved != nil }
        return matches.filter(\.preference.starred) + SkillLibrary.Category.allCases.flatMap { category in
            matches.filter { $0.category == category && !$0.preference.starred }
        }
    }
    var highlightedSkill: SkillLibrary.Entry? { enabledSkills.dropFirst(skillIndex).first }

    func moveSkillHighlight(_ offset: Int) {
        let count = enabledSkills.count
        if count > 0 { skillIndex = (skillIndex + offset + count) % count }
    }
    func pickHighlightedSkill() { if let entry = highlightedSkill { pickSkill(entry) } }
    func pickSkill(_ entry: SkillLibrary.Entry) {
        guard let skill = entry.resolved else { return }
        chosenSkill = skill
        draft = ""
    }
    func dismissSkills() { skillsDismissed = true }
    func removeSkill() { chosenSkill = nil }

    /// Reloads learnings after a turn ends and announces a new offer: "Learned for <skill>: <rule>".
    private func refreshLearnings() {
        let learnings = editor.app.learnings
        let known = Set(learnings.learnings.map(\.id))
        learnings.reload()
        for learning in learnings.learnings where !known.contains(learning.id) && learning.projectId == editor.project.id {
            editor.announce(LearningsModel.lineLabel(learning))
        }
    }

    func refreshSkills() {
        if skillPickerOpen || chosenSkill != nil {
            skillLibrary = loadSkills()
            skillIndex = 0
            if let chosenSkill { self.chosenSkill = skillLibrary.enabledSkill(named: chosenSkill.name) }
        }
    }

    var skillDraftReason: String? {
        // A priced draft writes its receipt into this project (r25 E1).
        if let reason = writeReason { return reason }
        if isRunning { return "Wait until the running turn finishes." }
        if skillDraftBusy { return "VoxClip is drafting a skill." }
        if skillDraftQuote != nil { return "Answer the skill price first." }
        return editor.app.shared == nil ? "The skill library is unavailable." : nil
    }

    func skillDraftReason(for turn: AgentTurn) -> String? {
        guard AgentSkillDraft.canDraft(turn) else { return "Only finished turns can be saved as a skill." }
        switch pricedBinding(for: turn.connector, model: turn.model) {
        case .ready: return skillDraftReason
        case .needsApproval: return AgentSkillDraft.keyApprovalReason
        case .unavailable(let reason): return reason
        }
    }

    var skillDraftPriceReason: String? {
        // The same write reason as Draft skill itself, and as Windows (KK4, WRITABILITY2).
        if let reason = writeReason ?? receiptRoomReason { return reason }
        if let prepared = skillDraftQuote, !keyApproved(prepared) {
            return AgentSkillDraft.keyApprovalReason
        }
        guard let amount = skillDraftQuote?.maximumUSD, let left = capLeft, left >= amount else {
            return "This request would exceed the video's cap."
        }
        return isRunning ? "Wait until the running turn finishes." : nil
    }

    @ObservationIgnored var showSkillSettings: @MainActor () -> Void = { openVoxClipSettings() }

    @discardableResult
    func prepareSkillDraft(_ turn: AgentTurn) -> Task<Void, Never>? {
        guard !closed, skillDraftReason(for: turn) == nil, let shared = editor.app.shared else { return nil }
        clearAllowRefusal(row: turn.id)
        skillDraftTurn = turn.id
        skillDraftError = nil
        skillDraftBusy = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer { skillDraftBusy = false; skillDraftTask = nil }
            do {
                // Priced only for the binding it really sends to, once that is ready (#112); never without one.
                guard case .ready(let binding) = pricedBinding(for: turn.connector, model: turn.model) else { return }
                let prepared = try await AgentSkillDraft.prepare(turn, shared: shared, connector: requestConnector(for: turn.connector),
                                                                 binding: binding)
                try Task.checkCancellation()
                if prepared.maximumUSD != nil {
                    guard keyApproved(prepared) else {
                        // The real check found a key: the row offers Allow for that binding from now on (#112).
                        noteNeedsApproval(prepared.binding)
                        skillDraftError = AgentSkillDraft.keyApprovalReason
                        return
                    }
                    skillDraftQuote = prepared
                } else { try await openSkillDraft(prepared, approved: false) }
            } catch { showSkillDraftError(error) }
        }
        skillDraftTask = task
        return task
    }

    func confirmSkillDraft() {
        guard !closed, !skillDraftBusy, skillDraftPriceReason == nil, let prepared = skillDraftQuote, let turnID = skillDraftTurn,
              let amount = prepared.maximumUSD, let hold = editor.videoSpendBudget.reservePurchase(amount, extra: 0) else { return }
        skillDraftQuote = nil
        skillDraftBusy = true
        paidSkillDraft = Task { [weak self] in
            guard let self else { hold.release(); return }
            var captured = false
            let capture: @MainActor @Sendable () -> Void = {
                guard !captured else { return }
                captured = true
                _ = hold.capture(amount)
                self.recordCharge(project: self.learningProject, turnID: turnID, label: "Save as skill", usd: amount)
            }
            let dispatch = AgentSkillDraft.Dispatch { Task { @MainActor in capture() } }
            let held = holdCharge(.init(dispatch: dispatch, capture: capture, withdrawn: { [weak self] in self?.paidSkillDraft?.cancel() }, skillDraft: true))
            defer {
                if let held { releaseCharge(held) }
                if dispatch.wasSent { capture() }
                hold.release()
                skillDraftBusy = false
                paidSkillDraft = nil
            }
            guard held != nil else { return }
            do {
                try Task.checkCancellation()
                try await openSkillDraft(prepared, approved: true, dispatch: dispatch)
            } catch { showSkillDraftError(error) }
        }
    }

    func cancelSkillDraftQuote() { skillDraftQuote = nil }

    /// A priced learning's edit, sent only when this thread approved its own binding (#112).
    func sendEdit(_ prepared: AgentSkillDraft.Prepared, dispatch: AgentSkillDraft.Dispatch) async throws -> JSONValue {
        try await prepared.sendEdit(approved: true, approvedIn: session, dispatch: dispatch)
    }

    private func openSkillDraft(_ prepared: AgentSkillDraft.Prepared, approved: Bool, dispatch: AgentSkillDraft.Dispatch? = nil) async throws {
        let app = editor.app
        guard let shared = app.shared else { return }
        let store = SkillEditorStore(shared: shared.root, data: app.locations.root)
        let markdown = try await prepared.send(approved: approved, approvedIn: session, dispatch: dispatch)
        dispatch?.markSent()
        try Task.checkCancellation()
        if !approved { _ = try store.validate(markdown) }
        app.skillsSettings.load(store)
        app.skillsSettings.openDraft(markdown, paid: approved)
        app.settingsPane = "skills"
        skillDraftTurn = nil
        if !closed && !editor.isLeaving && !purchasesHeld { showSkillSettings() }
    }

    private func showSkillDraftError(_ error: Error) {
        guard !closed, !(error is CancellationError) else { return }
        skillDraftError = (error as? SkillEditorStore.EditError)?.message ?? "VoxClip couldn't draft the skill. Your turn is unchanged."
    }

    var mentionQuery: String? { mentionQuery(in: draft) }

    private func mentionQuery(in text: String) -> String? {
        guard !mentionsDismissed, !skillPickerOpen, let at = text.lastIndex(of: "@"),
              at == text.startIndex || text[text.index(before: at)].isWhitespace else { return nil }
        let query = text[text.index(after: at)...]
        return query.contains(where: \.isNewline) ? nil : String(query)
    }

    var highlightedStyleKit: StyleKit? { highlightedStyleKit(in: draft) }

    private func highlightedStyleKit(in text: String) -> StyleKit? {
        mentionQuery(in: text).flatMap { styleKitMatches($0).dropFirst(styleKitIndex).first }
    }

    /// The kit last read out while the `@` list was open; cleared when the list closes, so reopening reads it again.
    private var announcedStyleKitID: String?
    private func announceStyleKit(_ kit: StyleKit) {
        announcedStyleKitID = kit.id
        editor.announce(styleKitAccessibilityName(kit))
    }
    /// The `@` list appeared: read the highlight unless a draft edit just did.
    func styleKitListAppeared() {
        if let kit = highlightedStyleKit, announcedStyleKitID != kit.id { announceStyleKit(kit) }
    }
    func styleKitListDisappeared() { announcedStyleKitID = nil }

    @discardableResult
    func moveStyleKitHighlight(_ offset: Int) -> Bool {
        guard let query = mentionQuery else { return false }
        let matches = styleKitMatches(query)
        let count = matches.count
        guard count > 0 else { return false }
        let previousIndex = styleKitIndex % count
        styleKitIndex = (previousIndex + offset + count) % count
        if styleKitIndex != previousIndex { announceStyleKit(matches[styleKitIndex]) }
        return true
    }

    func pickHighlightedStyleKit() -> Bool {
        guard let kit = highlightedStyleKit else { return false }
        pickStyleKit(kit)
        return true
    }

    func dismissMentions() -> Bool {
        guard mentionQuery != nil else { return false }
        mentionsDismissed = true
        return true
    }

    func styleKitMatches(_ query: String) -> [StyleKit] {
        guard let library = try? editor.app.openStyleKitLibrary() else { return [] }
        return Array(library.list().filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.mentionName.contains(query.lowercased()) }.prefix(8))
    }

    var currentStyleKitID: String? { editor.project.styleKit?.id ?? (try? editor.app.openStyleKitLibrary().defaultID) }

    func styleKitAccessibilityName(_ kit: StyleKit) -> String {
        "\(kit.name), \(kit.id == currentStyleKitID ? "Current kit" : "Not current"), \(kit.summary)"
    }

    func pickStyleKit(_ kit: StyleKit) {
        chosenStyleKit = kit
        if let at = draft.lastIndex(of: "@") { draft.removeSubrange(at...) }
    }

    func removeStyleKit() { chosenStyleKit = nil }

    private func loadSkills() -> SkillLibrary {
        guard let shared = editor.app.shared?.root else { return SkillLibrary(shipped: [:], creator: [:]) }
        return SkillLibrary.load(shared: shared, data: editor.app.locations.root)
    }
    var optionReason: String? {
        if let reason = publishReason(to: "change this setting") { return reason }
        if status.isApprovalRequired { return "Answer the key approval first." }
        return nil
    }

    func providerReason(_ provider: ProviderChoice) -> String? {
        // The busy period's agent is pinned until it ends (#112); held work doesn't lock the picker.
        agentChangeReason ?? localChatReason(provider)
            ?? editor.app.detectedStatus(provider).flatMap { connectorReason($0, provider: provider) }
    }

    /// Before detection a CLI's billing is unknown, never assumed to be its plan (#112).
    func billing(_ provider: ProviderChoice) -> String {
        guard let connector = ConnectorID(rawValue: provider.id) else { return "" }
        return AgentChatBinding.billingLabel(connector, signIn: editor.app.cliSignIn(connector))
    }

    func refreshProviders(all: Bool = false) async {
        guard !TestProcess.isRunning, !closed else { return }
        for provider in all ? providers : [provider].compactMap({ $0 }) {
            if Task.isCancelled || closed { return }
            await refreshProvider(provider)
        }
    }

    func refreshProvider(_ provider: ProviderChoice, using connector: (any LLMConnector)? = nil) async {
        guard await editor.app.connectorStatus(provider, using: connector) != nil, !closed else { return }
        announceAnswerableQuestion()
    }

    var disabledReason: String? {
        if editor.projectSwitchLocked { return EditorModel.chatSwitchReason }
        if status.isApprovalRequired { return "Approve this key for the thread to send." }
        // The one predicate (r25 E1): read-only, closing, or a recording that is missing. A usable recording being checked
        // again doesn't hold the chat.
        if let reason = editor.chatWriteReason { return reason }
        guard shownProvider != nil else { return Self.noAgentReason }
        if let connectorDisabledReason { return connectorDisabledReason }
        if let transcription { return "The chat starts when \(transcription.label) is transcribed · \(transcription.percent)%." }
        if !editor.capabilities.transcript { return EditorModel.chatRecordingMissingReason }
        return nil
    }

    /// The composer's connector reason. While busy it reads the pinned agent, which already passed these checks; while idle it
    /// reads the provider (#112). A check's Unavailable status counts only for the agent it checked.
    var connectorDisabledReason: String? {
        // The pinned agent already passed these checks; a replacement's URL, path or status applies only once idle (#112).
        if busy { return nil }
        guard let provider = shownProvider else { return nil }
        guard Self.supports(provider) else { return unsupportedReason(provider) }
        if let reason = localChatReason(provider) { return reason }
        if let id = ConnectorID(rawValue: provider.id), AgentChatSession.needsModel(id, model: editor.app.effectiveModel(for: provider)) {
            // A local server with no model selected can't chat, whatever its probe says; Send stays off and the draft stays.
            return connectorReason(.noModels, provider: provider)
        }
        return editor.app.detectedStatus(provider).flatMap { connectorReason($0, provider: provider) }
    }

    static func supports(_ provider: ProviderChoice) -> Bool {
        [ConnectorID.claudeCode, .codex, .anthropic, .openai, .ollama, .lmstudio].contains { $0.rawValue == provider.id }
    }

    private func localChatReason(_ provider: ProviderChoice) -> String? {
        editor.app.localServerHost(provider) == nil ? nil : "For chat, use a server on this Mac or choose another connector."
    }

    func connectorReason(_ status: ConnectorStatus, provider: ProviderChoice) -> String? {
        switch status {
        case .ready, .cancelled: nil
        case .cliTooOld(let version, _): "\(provider.shortName) \(version) can't use VoxClip's chat tools. Update \(provider.shortName), or switch to Claude Code."
        case .cliMissing: "\(provider.shortName) isn't installed. \(provider.cli?.installHint ?? "Set it up in Settings › AI.")"
        case .cliSignedOut: "\(provider.shortName) isn't signed in. \(provider.cli?.signInHint ?? "Sign in from Settings › AI.")"
        case .needsKey: "Add your \(provider.shortName) API key in Settings › AI, or switch agents."
        case .noModels: "Choose a model for \(provider.shortName) in Settings › AI."
        case .notRunning: "\(provider.shortName) isn't running. Start it, or switch agents."
        case .unavailable(let reason): reason
        }
    }

    private var transcription: AgentSuggestions.Transcription? {
        guard !editor.transcribed || editor.transcriptionStatus != nil || editor.transcription.isRunning else { return nil }
        let label = editor.recordingLabel(editor.project.media.source.contentKey)
        let percent = Int(((editor.transcription.progress?.fraction ?? editor.progressFraction ?? 0).clamped(to: 0...1) * 100).rounded())
        return .init(label: label, percent: percent)
    }

    private struct ShapeIdeas: Decodable {
        struct Idea: Decodable { let id: String; let label: String; let prompt: String?; let runs: SkillLibrary.Run? }
        let noWordsReason: String
        let ideas: [Idea]
    }

    @ObservationIgnored private lazy var shapeIdeas: ShapeIdeas? = {
        guard let root = editor.app.shared?.root,
              let data = try? Data(contentsOf: root.appendingPathComponent("data/agent-shape-chips.json")) else { return nil }
        return try? JSONDecoder().decode(ShapeIdeas.self, from: data)
    }()

    private func shapeReason(_ catalog: ShapeIdeas) -> String? {
        let clock = editor.recordingClock ?? ProjectClock.build(editor.project)
        guard clock.words.contains(where: { $0.kind == .word }) else { return catalog.noWordsReason }
        return disabledReason
    }

    @ObservationIgnored private lazy var skillBindings = editor.app.shared.map { SkillLibrary.suggestionBindings(shared: $0.root) } ?? [:]

    var chips: [AgentSuggestions.Chip] {
        var chips = AgentSuggestions.chips(state: .init(project: editor.project, lengthSeconds: Int(editor.sourceDuration.rounded()),
                                                       transcribing: transcription, next: next), skillBindings: skillBindings)
        if let shapeIdeas {
            let reason = shapeReason(shapeIdeas)
            let library = loadSkills()
            chips += shapeIdeas.ideas.map { idea in
                let skill = idea.runs.flatMap { library.binding(for: $0)?.skill }
                let label = skill.map { "\(idea.label) · \($0.name)" } ?? idea.label
                return AgentSuggestions.chip(idea.id, label, prompt: idea.prompt ?? idea.label, reason: reason, skill: skill?.name)
            }
        }
        for action in AgentSuggestions.WorkspaceAction.allCases {
            let chip = action.chip(reason: workspaceActionReason(action))
            if let index = chips.firstIndex(where: { $0.id == chip.id }) { chips[index] = chip }
            else { chips.append(chip) }
        }
        return chips
    }

    func chipReason(_ chip: AgentSuggestions.Chip) -> String? {
        if let action = AgentSuggestions.WorkspaceAction(rawValue: chip.id) { return workspaceActionReason(action) }
        if let shapeIdeas, shapeIdeas.ideas.contains(where: { $0.id == chip.id }) { return shapeReason(shapeIdeas) }
        return chip.reason ?? disabledReason
    }

    func chipTitle(_ chip: AgentSuggestions.Chip) -> String {
        guard chip.id == AgentSuggestions.WorkspaceAction.makeItPostable.rawValue,
              let clip = editor.renderedActiveClipID, chipReason(chip) == nil else { return chip.label }
        return editor.makeItTitle(clipID: clip)
    }

    func useChip(_ chip: AgentSuggestions.Chip) async {
        guard !closed, chipReason(chip) == nil else { return }
        guard let action = AgentSuggestions.WorkspaceAction(rawValue: chip.id) else {
            if let run = shapeIdeas?.ideas.first(where: { $0.id == chip.id })?.runs {
                let binding = loadSkills().binding(for: run)
                await send(chip.prompt, skill: binding?.skill)
                if let fallback = binding?.notice { postNotice(fallback) }
                return
            }
            let request = chip.request(using: loadSkills())
            await send(request.text, skill: request.skill)
            return
        }
        switch action {
        case .cutFillers, .tightenPauses, .restoreCuts, .tightenScope: editor.runWorkspaceEdit(action)
        case .findClips: editor.requestFindClips()
        case .makeItPostable:
            if let clip = editor.renderedActiveClipID { editor.makeItPostable(clip) }
        }
    }

    private func workspaceActionReason(_ action: AgentSuggestions.WorkspaceAction) -> String? {
        if action.isLocalEdit { return editor.workspaceEditReason(action) }
        if let reason = editor.workspaceEditBlock { return reason }
        if editor.capabilities.aiBusy || editor.finding { return "Wait for the current work to finish." }
        switch action {
        case .findClips: return nil
        case .makeItPostable:
            guard let clip = editor.renderedActiveClipID else { return "Open a clip to make it postable." }
            return editor.canMakeItPostable(clip) ? nil : editor.makeItRecordingReason(clip) ?? "Open a clip with words to keep, and finish the current task first."
        case .cutFillers, .tightenPauses, .restoreCuts, .tightenScope: return nil
        }
    }

    var spendCap: Decimal? { editor.videoSpendBudget.cap }
    var capLeft: Decimal? { editor.videoSpendBudget.remaining }

    nonisolated static func purchaseAmount(_ event: AgentTurn.Event) -> Decimal? { AgentTurns.receiptAmount(event) }

    func setUp(_ connector: ConnectorID) {
        guard agentChangeReason == nil, editor.app.selectOnboardingConnector(connector.rawValue) else { return }
        selectedProviderID = connector.rawValue
        openVoxClipSettings(pane: "ai")
    }


    func switchToClaudeCode() {
        guard agentChangeReason == nil, let claude = providers.first(where: { $0.id == ConnectorID.claudeCode.rawValue }) else { return }
        if providerReason(claude) == nil { selectProvider(claude) }
        else { setUp(.claudeCode) }
    }

    func syncProject() {
        noteAim()
        validateWordAim()
        validateMarkAim()
        if let session, !keepsPendingSessionChange {
            session.updateProject(editor.project)
            syncedSessionBase = session.project
        }
        // The cards follow the project the chat now has: an Undo to before a question takes its card away (#114 W5).
        refreshActivity()
        announceAnswerableQuestion()
        if effectAdjustment != nil && adjustingEffectCard == nil { endEffectAdjustment() }
    }

    private func validateWordAim() {
        guard let aim, aim.kind == .words else { return }
        if let available = editor.chatWordAim(aim.wordIds ?? []), available.recordingKey == aim.recordingKey { return }
        self.aim = nil
        postReset(Self.missingWordsNotice(clip: editor.project.edits.activeClipId))
    }

    /// A mark follows its source frame on the clip clock; a trim or delete that cuts the frame drops it (ADR-R48).
    private func validateMarkAim() {
        guard let aim, aim.kind == .mark else { return }
        if let placed = aim.resolvingMark(in: editor.project) {
            if placed != aim { self.aim = placed }
            return
        }
        self.aim = nil
        postReset(Self.markCutNotice)
    }

    func resetOnReload() {
        // The reloaded file's saved queue replaces the one in memory, matched by ID (#112). The file is what the session and
        // the editor agree on now (r24 D1): the live rows the session records into it again are its own change.
        if session != nil { syncedSessionBase = editor.project }
        session?.reloadProject(editor.project)
        allowRefusals.removeAll()
        // The file wins: a saved row it brings back as held replaces the quoted refusal of that same row, matched by the
        // row's ID and never by text, so the request is not both quoted and runnable.
        let held = Dictionary(uniqueKeysWithValues: (editor.project.agentThread?.turns ?? []).filter { $0.state == .queued }.map { ($0.id, $0.request) })
        let projectID = editor.project.id
        let matches: (QuoteEntry) -> Bool = { entry in
            guard entry.sourceProjectID == projectID, let id = entry.sourceTurnID, let row = held[id] else { return false }
            return AgentChatSession.ran(entry.request, as: row, rowID: id)
        }
        let reconciled = quote.filter(matches)
        quote.removeAll(where: matches)
        // Their speech goes with them (r23 C6): a later refusal of the same request, under its same acceptance number, is
        // said again, as Edit and Dismiss already allow.
        for entry in reconciled { announcedQuote.remove(entry.key) }
        endEffectAdjustment()
        effectEditRedo = nil
        retargetedEffectKeys.removeAll()
    }

    func clearEffectEditRedo() {
        effectEditRedo = nil
    }

    /// Returns true once the request is accepted.
    @discardableResult
    func send(_ text: String, steer: Bool = false, context: [AgentTurn.Context] = [], aim: AgentAim? = nil, skill: ResolvedSkill? = nil,
              preserveWhitespace: Bool = false, styleKit: StyleKit? = nil, startsNewTurn: Bool = false,
              answering: AgentChatSession.TurnKey? = nil, fromComposer: Bool = false, onAccepted: () -> Void = {}) async -> Bool {
        let text = preserveWhitespace ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !text.isEmpty, disabledReason == nil, let session else { return false }
        // A send starts from a fresh passing line, cleared before the project syncs: the sync's own aim check can post a
        // line, such as a quoted mark whose frame was cut, and that one stays with this send (#114 D3, r17 R9, as main). The
        // quote has its own rows and stays (#112).
        clearNotice()
        syncProject()
        sending += 1
        defer { sending -= 1 }
        // Only the composer's own text is the creator's: an answer button or a chip sends the model's or the app's words, also
        // when they came back into the composer.
        var request = AgentTurn.Request(text: text, context: context, aim: aim ?? currentAim, skill: skill, styleKit: styleKit,
                                        writtenByCreator: fromComposer && !draftIsNotCreators)
        if fromComposer, !busy, openQuestions.isEmpty {
            let sequence = session.nextSequence()
            request.acceptance = sequence
            pendingDraft = (sequence, draft, draftSelection, selectionAttachments, draftIsNotCreators)
        }
        defer { if let sequence = request.acceptance, pendingDraft?.sequence == sequence { pendingDraft = nil } }
        let refusal: AgentChatSession.Refusal?
        if steer { refusal = await session.submitSteer(request, onAccepted: onAccepted) }
        else {
            refusal = await session.submit(request, startsNewTurn: startsNewTurn, answering: answering) {
                onAccepted()
                syncProject()
            }
        }
        // Refused before the chat accepted it: back into the composer or into the quote, so the request is never lost.
        if let refusal {
            if fromComposer {
                self.aim = request.aim
                postNotice(refusal.reason)
                editor.announce(refusal.reason)
            } else { showRefusal(request, reason: refusal.reason) }
            return false
        }
        announceAnswerableQuestion()
        return true
    }

    /// True when the composer holds nothing: no text, attachments, aim chip, skill or style kit.
    var composerIsEmpty: Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && aim == nil
            && chosenSkill == nil && chosenStyleKit == nil
    }

    /// The composer can take this request back: it holds nothing but, at most, the aim the request itself kept (#112).
    private func composerTakes(_ request: AgentTurn.Request) -> Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && (aim == nil || aim == request.aim)
            && chosenSkill == nil && chosenStyleKit == nil
    }

    /// One request the chat didn't send, in the quote (#112): the whole request, its reason, and the order the chat accepted
    /// it in.
    struct QuoteEntry: Equatable, Identifiable {
        let key: String
        let request: AgentTurn.Request
        let reason: String
        let sequence: UInt64
        /// The saved queued row this request was refused from, so a reload that brings that row back replaces it (#112).
        var sourceTurnID: String? = nil
        /// The project that row belonged to. Another project's row, or another request under a repeated id, leaves the quote.
        var sourceProjectID: String? = nil
        var id: String { key }
    }

    /// The quote (#112, #114's Unsent with the whole request, its reason, and its own Edit and Dismiss). Invariant: every
    /// request the chat didn't send and the composer didn't take back has exactly one entry, in the order the chat accepted
    /// it. An entry leaves only through its own Edit, which moves the request whole into the composer, or its own Dismiss.
    /// Memory only: nothing here is saved, and it takes none of the thread's capacity. Keep, Discard, edit results and errors
    /// never hide or clear it. Each entry is keyed by its acceptance and announced once.
    private(set) var quote: [QuoteEntry] = []
    @ObservationIgnored private var announcedQuote: Set<String> = []

    static let editBlockedReason = "Send or clear the composer first."

    /// Why a quote entry's Edit can't run now, or nil (#112): the composer must hold no text, attachments, skill or kit. An
    /// aim chip alone doesn't block it; Edit replaces it with the entry's aim.
    var quoteEditReason: String? {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && chosenSkill == nil
            && chosenStyleKit == nil ? nil : Self.editBlockedReason
    }

    /// The quote's line for an entry: #114's notice, “Not sent: “…””, with its reason.
    static func quoteAnnouncement(_ entry: QuoteEntry) -> String {
        AgentChatSession.notSentNotice([entry.request.text]) + ". \(entry.reason)"
    }

    /// Adds what the session handed back to the quote, in acceptance order, and announces what is new.
    private func addToQuote(_ items: [AgentChatSession.RefusedRequest]) {
        guard !items.isEmpty else { return }
        var said: [String] = []
        for item in items {
            if let pendingDraft, pendingDraft.sequence == item.sequence, item.sourceTurnID == nil,
               item.reason == AgentChatSession.checkFailedReason, composerTakes(item.request) {
                draft = pendingDraft.text
                draftIsNotCreators = pendingDraft.notCreators
                draftSelection = pendingDraft.selection
                attachments = item.request.context
                selectionAttachments = pendingDraft.selected
                aim = item.request.aim
                chosenSkill = item.request.skill
                chosenStyleKit = item.request.styleKit
                said.append(item.reason)
                continue
            }
            let entry = QuoteEntry(key: item.key, request: item.request, reason: item.reason, sequence: item.sequence,
                                   sourceTurnID: item.sourceTurnID, sourceProjectID: item.sourceProjectID)
            place(entry)
            if announcedQuote.insert(entry.key).inserted { said.append(Self.quoteAnnouncement(entry)) }
        }
        if !said.isEmpty { editor.announce(said.joined(separator: " ")) }
    }

    private func place(_ entry: QuoteEntry) {
        if let index = quote.firstIndex(where: { $0.key == entry.key }) { quote[index] = entry } else { quote.append(entry) }
        quote.sort { ($0.sequence, $0.key) < ($1.sequence, $1.key) }
    }

    /// Puts a request back into the composer whole: text, attachments, aim, skill or kit, and whether its words are the
    /// creator's.
    private func putInComposer(_ request: AgentTurn.Request) {
        let generated = request.skill.map { "/\($0.name)" } ?? request.styleKit.map { "Apply @\($0.mentionName)." }
        draft = request.text == generated ? "" : request.text
        draftIsNotCreators = !request.writtenByCreator && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        draftSelection = nil
        attachments = request.context
        selectionAttachments = []
        aim = request.aim
        chosenSkill = request.skill
        chosenStyleKit = request.styleKit
    }

    /// Moves an entry's request whole into the composer and removes the entry (#112). It does nothing while
    /// `quoteEditReason` is set.
    @discardableResult
    func editQuoted(key: String) -> Bool {
        guard quoteEditReason == nil, let index = quote.firstIndex(where: { $0.key == key }) else { return false }
        let entry = quote.remove(at: index)
        announcedQuote.remove(entry.key)
        let moved = entry.request
        putInComposer(moved)
        // Focus goes to the composer with it, and the move is said (#112).
        focusComposer(includeSelection: false)
        editor.announce(Self.editedAnnouncement(moved.text))
        return true
    }

    /// Removes one entry from the quote; the others and the composer stay as they are (#112). Focus goes to the next entry's
    /// Edit (`quoteFocusKey`), or to the composer after the last one, and the dismissal is said.
    @discardableResult
    func dismissQuoted(key: String) -> Bool {
        guard let index = quote.firstIndex(where: { $0.key == key }) else { return false }
        let entry = quote.remove(at: index)
        announcedQuote.remove(key)
        if index < quote.count {
            quoteFocusKey = quote[index].key
            quoteFocusRevision &+= 1
        } else {
            quoteFocusKey = nil
            focusComposer(includeSelection: false)
        }
        editor.announce(Self.dismissedAnnouncement(entry.request.text))
        return true
    }

    /// The quote entry whose Edit takes focus after the last Dismiss, or nil for the composer, and a revision so the same
    /// entry can take it again (#112).
    private(set) var quoteFocusKey: String?
    private(set) var quoteFocusRevision = 0

    static func editedAnnouncement(_ text: String) -> String { "Moved to the composer: “\(text)”." }
    static func dismissedAnnouncement(_ text: String) -> String { "Dismissed: “\(text)”." }

    /// A refusal the chat returned rather than recorded (#112): the request goes back into the composer when it holds
    /// nothing but, at most, the request's own aim, and into the quote otherwise; either way its reason shows on the line
    /// and is announced every time.
    private func showRefusal(_ request: AgentTurn.Request, reason: String) {
        let sequence = request.acceptance ?? session?.nextSequence() ?? UInt64(quote.count + 1)
        let entry = QuoteEntry(key: "refused-\(sequence)", request: request, reason: reason, sequence: sequence)
        postNotice(reason)
        if composerTakes(entry.request) {
            putInComposer(entry.request)
            editor.announce(reason)
        } else {
            place(entry)
            announcedQuote.insert(entry.key)
            editor.announce(Self.quoteAnnouncement(entry))
        }
    }

    /// Whether the composer's own chip (its stored aim, never the active clip it falls back to) resolves inside `scope`: a
    /// mark, range or words on that clip, or any chip for a full-take question (#114 V4, #112).
    private func chipResolves(inside scope: AgentChatScope) -> Bool {
        guard let aim else { return false }
        guard let clip = scope.clipID else { return true }
        if aim.kind == .change {
            return AgentChatScope.resolve(request: .init(text: "", aim: aim), in: editor.project) == scope
        }
        return aim.clipId == clip
    }

    /// A question card's answer is an ordinary request that answers its own card (#114 R2, V4; #112): the card's turn goes
    /// to the chat with it. It keeps the composer's chip and attached context only when the chip resolves inside the asking
    /// turn's scope; otherwise it aims at that scope (its clip, or the full take), so it never answers another card. The
    /// draft stays. It goes out only while that card can answer.
    @discardableResult
    func answer(_ text: String, to turn: AgentChatSession.TurnKey) async -> Bool {
        guard let card = openQuestions.first(where: { $0.turn == turn }), questionReason(for: card) == nil else { return false }
        let keepsChip = chipResolves(inside: card.scope)
        let context = keepsChip ? attachments : []
        if keepsChip {
            attachments = []
            selectionAttachments = []
        }
        let answerAim: AgentAim = keepsChip ? (aim ?? currentAim) : .clip(card.scope.clipID)
        return await send(text, context: context, aim: answerAim, answering: card.turn)
    }

    func submitDraft(steer: Bool = false) async {
        // The draft keeps the skill's name; its effective text is read at send, so a Save or Restore in Settings reaches it.
        let skill = chosenSkill.flatMap { loadSkills().enabledSkill(named: $0.name) }
        if chosenSkill != nil, skill == nil {
            chosenSkill = nil
            return
        }
        guard !closed, draftReason == nil else { return }
        let kit = chosenStyleKit
        let preserveWhitespace = skillQuery != nil
        let message = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? skill.map { "/\($0.name)" } ?? kit.map { "Apply @\($0.mentionName)." } ?? "" : draft
        await send(message, steer: steer && skill == nil && kit == nil, context: attachments, skill: skill, preserveWhitespace: preserveWhitespace,
                   styleKit: kit, fromComposer: true) {
            draft = ""
            draftSelection = nil
            chosenSkill = nil
            chosenStyleKit = nil
            attachments = []
            selectionAttachments = []
        }
    }

    func focusComposer(includeSelection: Bool) {
        if includeSelection {
            attachSelection(selectionContexts(), adding: true)
        }
        focusRevision += 1
    }

    func insertTimelineTime(_ seconds: Double) {
        let text = AgentAim.time(seconds)
        let selection = draftSelection.flatMap { Range($0, in: draft) } ?? draft.endIndex..<draft.endIndex
        let offset = selection.lowerBound.utf16Offset(in: draft)
        draft.replaceSubrange(selection, with: text)
        draftSelection = NSRange(location: offset + text.utf16.count, length: 0)
        timeInsertionRevision += 1
    }

    func aimLabel(_ aim: AgentAim) -> String? {
        switch aim.kind {
        case .range, .mark:
            return aim.label(clip: aim.clipId.flatMap(editor.clipNumber).map { "Clip \($0)" })
        case .words:
            let ids = Set(aim.wordIds ?? [])
            let text = editor.words.filter { ids.contains($0.id) }.map { editor.project.edits.corrections[$0.id] ?? $0.text }.joined(separator: " ")
            return aim.label(words: text)
        case .change:
            return aim.label(change: turns.first(where: { $0.id == aim.turnId })?.changes.first(where: { $0.id == aim.changeId })?.label)
        case .clip, .moment: return aim.label()
        }
    }

    private func selectionContexts() -> [AgentTurn.Context] {
        let clipId = editor.renderedActiveClipID
        let clock = ProjectClock.build(editor.project)
        if !editor.timelineItemSelection.isEmpty {
            return editor.timelineItemSelection.sorted { $0.value < $1.value }.compactMap { item -> AgentTurn.Context? in
                let kind: String
                switch item {
                case .clip(let id): return .init(kind: .clip, clipId: id)
                case .part(let id):
                    guard let clip = editor.activeClip, let parts = clip.parts,
                          let index = parts.firstIndex(where: { $0.id == id }) else { return nil }
                    return partContext(in: clip.id, part: parts[index], index: index, clock: clock)
                case .effect: kind = "effect"
                case .footage: kind = "footage"
                case .motion: kind = "motion"
                case .music: kind = "music"
                case .contextDemo: kind = "context demo"
                case .voice: kind = "voice"
                case .scene: kind = "graphics"
                }
                return .init(kind: .laneItem, clipId: clipId, itemId: item.value, itemKind: kind)
            }
        }
        if let range = editor.askClaudeTimeRange ?? editor.timelineAskClaudeTimeRange {
            if let rangeAim = editor.chatRangeAim(range, clipID: clipId) { aim = rangeAim }
        }
        return []
    }

    private func partContext(in clipId: String, part: ClipPart, index: Int, clock: ProjectClock) -> AgentTurn.Context {
        .init(kind: .part, clipId: clipId, part: index + 1, sourceKey: clock.region(of: part.startWordId)?.key,
              startWordId: part.startWordId, endWordId: part.endWordId)
    }

    func toggleModeMenu() { modeMenuRevision += 1 }

    func consumeModeMenuRequest() -> Bool {
        guard consumedModeMenuRevision != modeMenuRevision else { return false }
        consumedModeMenuRevision = modeMenuRevision
        return true
    }

    func attach(_ context: AgentTurn.Context) {
        selectionAttachments.removeAll { $0 == context }
        if !attachments.contains(context) { attachments.append(context) }
    }

    func attachSelection(_ contexts: [AgentTurn.Context], adding: Bool) {
        if !adding {
            attachments.removeAll { selectionAttachments.contains($0) }
            selectionAttachments = []
        }
        for context in contexts where !attachments.contains(context) {
            selectionAttachments.append(context)
            attachments.append(context)
        }
    }

    func remove(_ context: AgentTurn.Context) {
        selectionAttachments.removeAll { $0 == context }
        attachments.removeAll { $0 == context }
    }

    var mentions: [Mention] {
        let clock = ProjectClock.build(editor.project)
        let recordings = clock.regions.map { Mention(label: $0.label, context: .init(kind: .recording, sourceKey: $0.key)) }
        let clips = editor.project.edits.clips.flatMap { clip -> [Mention] in
            let context = AgentTurn.Context(kind: .clip, clipId: clip.id)
            let parts = (clip.parts ?? []).enumerated().map { index, part -> Mention in
                let context = partContext(in: clip.id, part: part, index: index, clock: clock)
                return Mention(label: "\(editor.scopeName(clip.id)) · \(attachmentLabel(context))", context: context)
            }
            return [Mention(label: attachmentLabel(context), context: context)] + parts
        }
        let panels = ["captions", "music", "rewrite", "export", "outline"].map {
            Mention(label: $0.capitalized, context: .init(kind: .panel, panel: $0))
        }
        return recordings + clips + panels
    }

    func attachmentLabel(_ context: AgentTurn.Context) -> String {
        if context.kind == .clip, let id = context.clipId { return editor.scopeName(id) }
        if context.kind == .recording, let key = context.sourceKey { return editor.recordingLabel(key) }
        let fallback = contextLabel(context)
        if context.kind == .timeRange, let start = context.startSeconds, let end = context.endSeconds {
            let clock = ProjectClock.build(editor.project)
            let region = clock.regions.first { $0.key == context.sourceKey }
            let offset = region.map { Double($0.offsetSamples) / Double(clock.sampleRate) } ?? 0
            let bounds = "\(EditorModel.clock(start - offset))–\(EditorModel.clock(end - offset))"
            return region.map { "\($0.label) \(bounds)" } ?? bounds
        }
        guard let startID = context.startWordId, let endID = context.endWordId else { return fallback }
        let clock = ProjectClock.build(editor.project)
        guard let start = clock.words.first(where: { $0.id == startID }), let end = clock.words.first(where: { $0.id == endID }),
              let region = clock.region(of: startID), region.key == clock.region(of: endID)?.key else { return fallback }
        let offset = Double(region.offsetSamples) / Double(clock.sampleRate)
        func time(_ seconds: Double) -> String {
            let value = Int(max(0, seconds - offset))
            return "\(value / 60):\(String(format: "%02d", value % 60))"
        }
        return "\(fallback) · \(region.label) \(time(start.start))–\(time(end.end))"
    }

    func close() {
        skillDraftTask?.cancel()
        settleCharges()
        editor.app.unregisterChat(self, project: learningProject)
        closed = true
        endEffectAdjustment()
        if let session {
            // Every reader of the editor goes first (r23 C4): a run the close stops can still be finishing its preparation,
            // and it then reads the session's own defaults, never this chat or its editor.
            session.readContext = nil
            session.readReviewLevel = nil
            session.markedFrame = nil
            session.onMarkCut = nil
            session.onPicturesCapped = nil
            session.onPictureUnavailable = nil
            session.admitsRunningRow = nil
            session.acceptResume = nil
            session.writeReason = nil
        }
        session?.close()
        session = nil
        activity = .idle()
    }

    func stop() {
        session?.stop()
        if generatingOfferID != nil { paidVersions.stop() }
    }

    /// Requests the composer's Stop cancels: running turns, those still checking their connector, and a paid version.
    var stopAllCount: Int { max(activity.stoppableRequestCount, workingRows.count) + (generatingOfferID == nil ? 0 : 1) }

    /// The composer's stop command. One running row owns Stop, so the composer doesn't repeat it. One run with waiting
    /// work is Stop and hold. A check with no running row keeps Stop. Several stoppable requests are Stop all.
    enum ComposerStop: Equatable { case preflight, all(Int), hold }

    var composerStop: ComposerStop? {
        guard stopAvailable else { return nil }
        let count = stopAllCount
        if count > 1 { return .all(count) }
        if !workingRows.isEmpty { return queuedBubbles.isEmpty ? nil : .hold }
        return .preflight
    }

    var composerStopLabel: String {
        switch composerStop {
        case .all(let count): "Stop all (\(count))"
        case .hold: "Stop and hold"
        case .preflight, nil: "Stop"
        }
    }

    var composerStopHelp: String {
        switch composerStop {
        case .all(let count): "Stop all \(count) running requests at the next safe point"
        case .hold: "Stop this request and hold queued work. Escape."
        case .preflight, nil: "Stop at the next safe point"
        }
    }

    enum ComposerShortcut: Equatable { case none, stop, stopAndHold }

    /// Escape on an empty draft. Stop and hold is named when one run still has waiting work; otherwise Escape stops.
    func composerShortcut(escape: Bool, draftEmpty: Bool) -> ComposerShortcut {
        guard escape, draftEmpty else { return .none }
        if composerStop == .hold { return .stopAndHold }
        // Escape never ends a paid request; its Stop is a click.
        return isRunning || busy ? .stop : .none
    }

    func stopFromComposer() {
        let command = composerStop
        let count = stopAllCount
        let wasRunning = stopAvailable
        stop()
        switch command {
        case .all: editor.announce("Stopping all \(count) requests.")
        case .hold: editor.announce("Stopping this request and holding queued work.")
        case .preflight: editor.announce("Stopping request.")
        case nil: if wasRunning { editor.announce("Stopping request.") }
        }
    }

    func stop(turnID: String) { session?.stop(turnID: turnID) }

    /// Why a queued row's × can't remove it now, or nil (r23 C7). The queue's rows are saved without the recording, so only a
    /// project the chat can't change at all keeps them; the × then stays in sight, disabled, with this reason.
    var removeQueuedReason: String? {
        if editor.projectSwitchLocked { return "Wait for the project switch to finish." }
        guard editor.capabilities.writable else {
            return "This project opened read-only, so the chat can't change it. Save a copy to edit."
        }
        return nil
    }

    /// Why row `id`'s × can't remove it now, or nil. A relink waiting for Use It holds the row. A waiting row that holds a
    /// receipt otherwise leaves like any other: its receipt moves into the history, which the chat's row merge takes
    /// without the recording (r25 E1).
    func removeQueuedReason(id: String) -> String? {
        if editor.mediaRelinkCandidate != nil { return "Finish locating the recording first." }
        return removeQueuedReason
    }

    /// A queued row's ×: the request leaves the queue and its saved row goes (#112). Focus moves to the next activity row,
    /// or the composer when that was the last one.
    @discardableResult
    func removeQueued(id: String) -> Bool {
        guard removeQueuedReason(id: id) == nil else { return false }
        let removed: Bool
        if let session {
            // From the editor's latest project first, as Send does (r24 D1): the chat's copy can be older than a write the
            // editor made since, such as a measured take.
            syncProject()
            removed = session.removeQueued(id: id)
            if removed { syncSessionProject(name: "Remove queued request") }
        } else {
            guard persistedQueuedTurns.contains(where: { $0.id == id }),
                  let updated = try? AgentTurns.removeQueued(editor.project, turnId: id, pinned: pinnedTurnIDs) else { return false }
            // Through the same row merge as the chat's own × (r25 E6), so it works without the recording.
            removed = editor.mergeChatRows(of: updated, name: "Remove queued request")
        }
        if removed { noteActivityFocus(removed: id) }
        return removed
    }

    private func noteActivityFocus(removed id: String) {
        let next = activityList.first { $0.id != id && $0.id != "run-on" }
        activityFocus = next.map { .row($0.id) } ?? .composer
    }

    /// Run on (#112): runs the saved queue on the agent its header named. It carries that agent's binding, so a change since
    /// is refused, said on the composer line, and the header shows the new agent.
    func resumeQueued(binding: String? = nil) {
        guard !closed, disabledReason == nil, needsResumeQueued, let session else { return }
        syncProject()
        if let refusal = session.resumeQueued(binding: binding) {
            postNotice(refusal)
        } else if let line, line == EditorModel.restoreRoomNotice || Self.pauseLines.contains(line) {
            // The hold released, so the restore warning goes with it, as a send clears it (r22 B7); a newer line stays.
            clearNotice()
        }
        refreshActivity()
    }

    func waitUntilIdle() async {
        await session?.waitUntilIdle()
    }

    /// Allow or Not Now. Allow carries the binding the banner showed; when the agent changed since, it is refused, the hold
    /// ends and the reason shows on the composer line (#112).
    func respond(_ approval: AgentChatApproval, allow: Bool) async {
        guard let session, !allow || allowReason == nil else { return }
        if allow { sending += 1 }
        defer { if allow { sending -= 1 } }
        if let refusal = await session.respond(to: approval, allow: allow) { postNotice(refusal) }
        refreshActivity()
        announceAnswerableQuestion()
    }

    func setMode(_ mode: AgentThread.Mode) {
        guard optionReason == nil, self.mode != mode else { return }
        // A chat setting is a decision: the line from before it goes once the mode changes (#114 J4).
        decide {
            chosenMode = mode
            var project = editor.project
            var changed = true
            if project.agentThread != nil { project.agentThread?.mode = mode; changed = update(project, name: "Change chat mode") != nil }
            return changed
        }
    }

    /// Chooses the chat's agent. While busy the picker waits (#112); while idle the choice applies at the next idle → busy
    /// edge, and nothing already held is touched: Allow and Run on carry the agent they showed.
    func selectProvider(_ provider: ProviderChoice) {
        guard provider.id != self.provider?.id, providerReason(provider) == nil, Self.supports(provider) else { return }
        selectedProviderID = provider.id
        // A card the last agent's check kept from answering can answer with this one: say it once (#114 A2).
        announceAnswerableQuestion()
    }

    /// The editor's live context, read by the session at each admission and step (#112).
    private var liveContext: AgentChatSession.Context {
        .init(clipID: editor.renderedActiveClipID, playhead: editor.playhead, capLeft: capLeft)
    }

    /// Makes the chat's one session when the chat attaches (#112). It is never replaced: the provider is read at each idle →
    /// busy edge, and the review level and live context at each admission and step.
    private func attachSession() {
        guard session == nil, !closed, let shared = editor.app.shared else { return }
        do {
            let projectURL = editor.document.fileURL
            let session = try AgentChatSession(project: editor.project, shared: shared,
                provider: { [weak self] in self?.provision() ?? .refused(Self.noAgentReason) }, projectURL: projectURL,
                finishedFrames: { [weak editor] project, clipID, times in
                    guard let editor else { throw CancellationError() }
                    let request = try await editor.finishedRenderRequest(project: project, clipID: clipID)
                    return try await HarnessFinishedFrames.draw(request, project: project, projectURL: projectURL, times: times)
                },
                // Pages are made only while the scene switch is on (scene plan package 5); off, the tools are unknown.
                sceneHost: SceneToolHost.make(locations: editor.app.locations, shared: shared, projectURL: projectURL, render: { [weak editor] project, clipID in
                    guard let editor else { throw CancellationError() }
                    return try await editor.finishedRenderRequest(project: project, clipID: clipID)
                }),
                check: { [weak editor] project, clipID, names in
                    await MediaTimelineCheck.run(project: project, clipID: clipID, names: names, shared: shared, projectURL: projectURL,
                                                 render: { [weak editor] project, clipID in
                                                     guard let editor else { throw CancellationError() }
                                                     return try await editor.finishedRenderRequest(project: project, clipID: clipID)
                                                 })
                }, agentWorkers: editor.makeIt.agentWorkers)
            session.readReviewLevel = { [weak self] in self?.editor.app.agentReviewLevel ?? .balanced }
            session.beginStatusProbe = { [weak self] in self?.editor.app.beginChatProbe($0) }
            session.readContext = { [weak self] in self?.liveContext ?? .init() }
            self.syncedSessionProjectRevision = session.projectRevision
            self.syncedSessionBase = session.project
            session.learnings = editor.app.learnings.store
            session.markedFrame = { [weak self] aim in await self?.markedImage(aim) }
            session.onMarkCut = { [weak self] fallback in self?.postNotice(Self.markCutRequestNotice(fallback)) }
            session.onPicturesCapped = { [weak self] pictures, positions in
                self?.postNotice(Self.picturesCappedNotice(pictures: pictures, positions: positions))
            }
            session.onPictureUnavailable = { [weak self] mark in self?.pictureUnavailable(mark) }
            session.saveProposal = { [weak self, weak session] project in
                guard let self, let session, self.session === session else { return nil }
                self.syncedSessionProjectRevision = session.projectRevision
                return self.update(project, name: "Chat proposal")
            }
            session.admitsRunningRow = { [weak self, weak session] turnID in
                guard let self, let session, self.session === session else { return false }
                return self.editorTakesRunningRow(turnID, from: session)
            }
            session.acceptResume = { [weak self, weak session] candidate in
                guard let self, let session, self.session === session else { return nil }
                guard let accepted = self.update(candidate, name: "Chat proposal") else { return nil }
                self.syncedSessionBase = accepted
                return accepted
            }
            // The one predicate (r25 E1): nothing starts, and nothing goes out, while the chat can't write the project.
            session.writeReason = { [weak self] in self?.editor.chatWriteReason }
            session.onChange = { [weak self, weak session] in
                guard let self, let session, self.session === session else { return }
                let previousStatus = self.status
                let knownOffers = Set(self.turns.flatMap(\.offers).map(\.id))
                self.sessionStatus = session.status
                self.next = session.next
                // The one observer of the answerable questions looks again after everything below (#114 A2), and only then:
                // a sync nested in the project update below doesn't say a question before the quote (r18 V5).
                self.holdsQuestionSpeech += 1
                defer {
                    self.holdsQuestionSpeech -= 1
                    self.announceAnswerableQuestion()
                }
                let projectChanged = session.projectRevision != self.syncedSessionProjectRevision
                if projectChanged { self.syncSessionProject(name: "Chat proposal") }
                // Everything said here comes after the project update (#114 decision 4, r17 R11): the activity, then the
                // progress and stop lines, then the quote, and last the question.
                self.refreshActivity()
                // A turn that finishes while another clip's turn still runs saves the project: its learning shows then.
                if case .running = session.status, !projectChanged {} else { self.refreshLearnings() }
                if let turn = self.turns.last {
                    self.announceProgress(turn, from: previousStatus)
                    for offer in turn.offers where offer.state == .offered && !knownOffers.contains(offer.id) {
                        let presentation = AgentOffers.presentation(offer, capLeft: self.capLeft)
                        self.editor.announce("\(turn.displayAgent) offered \(presentation.title.replacingOccurrences(of: " · ", with: ", ")).")
                    }
                }
                self.addToQuote(session.takeRefusedRequests())
            }
            self.session = session
            refreshActivity()
        } catch { postNotice(error.localizedDescription) }
    }

    /// Puts the session's project into the editor. Its revision counts as synced only once the editor takes it (r23 C7): a
    /// rejected update stays pending and is tried again at the session's next change. It is marked first so an update that
    /// reenters through the editor's own sync isn't applied twice.
    ///
    /// A change to the waiting rows alone is never the session's whole project (r24 D1): only those rows go onto the
    /// editor's latest project, with or without the recording, as do a refused change's waiting rows while the rest of it
    /// stays pending.
    private func syncSessionProject(name: String) {
        guard let session, session.projectRevision != syncedSessionProjectRevision else { return }
        let previous = syncedSessionProjectRevision
        syncedSessionProjectRevision = session.projectRevision
        let candidate = session.project
        if changesOnlyQueuedRows(candidate) {
            if !editor.mergeChatRows(of: candidate, name: name) { syncedSessionProjectRevision = previous }
            return
        }
        guard update(candidate, name: name) == nil else { return }
        syncedSessionProjectRevision = previous
        keepsPendingSessionChange = true
        defer { keepsPendingSessionChange = false }
        editor.mergeChatRows(of: candidate, name: name)
    }

    /// Whether `candidate`, the session's project, differs from the one the session and the editor last agreed on only in
    /// the chat's waiting rows (r24 D1). Compared as written when the values differ, so the write pass the chat's own saves
    /// go through (schema, defaults) isn't a change.
    private func changesOnlyQueuedRows(_ candidate: Project) -> Bool {
        guard let base = syncedSessionBase, base.id == candidate.id else { return false }
        func settled(_ project: Project) -> Project {
            var copy = project
            copy.modifiedAt = base.modifiedAt
            copy.title = base.title
            copy.agentThread?.turns.removeAll { $0.state == .queued }
            if copy.agentThread?.turns.isEmpty == true { copy.agentThread = nil }
            return copy
        }
        let next = settled(candidate), agreed = settled(base)
        if next == agreed { return true }
        guard let written = try? ProjectJSON.encode(next), let agreedWritten = try? ProjectJSON.encode(agreed) else { return false }
        return written == agreedWritten
    }

    /// A request's running row goes into the editor before the request goes out (r24 D8). When the editor can't take it, its
    /// recording missing, the line says why and the request waits behind Run on.
    private func editorTakesRunningRow(_ turnID: String, from session: AgentChatSession) -> Bool {
        if session.projectRevision != syncedSessionProjectRevision {
            let previous = syncedSessionProjectRevision
            syncedSessionProjectRevision = session.projectRevision
            if update(session.project, name: "Chat proposal") == nil { syncedSessionProjectRevision = previous }
        }
        return editor.project.agentThread?.turns.contains(where: { $0.id == turnID && $0.state == .running }) == true
    }

    @discardableResult private func update(_ project: Project, name: String) -> Project? {
        guard project != editor.project else { return project }
        editor.rememberAgentPreviewScopes(in: project)
        return editor.replace(project, name: name, joinsEarlierUndo: name == "Chat proposal", fromAgentChat: true)
    }

    private func announceProgress(_ turn: AgentTurn, from previous: AgentChatSession.Status) {
        guard previous != status else { return }
        switch status {
        case .running(_, let step):
            if case .running(_, let previousStep) = previous, step == previousStep { return }
            editor.announce("\(turn.displayAgent) is working, step \(step).")
        case .finished:
            if turn.isPending, let change = turn.changes.first {
                editor.announce("\(turn.displayAgent) proposed \(change.label), pending. Keep, Undo.")
            } else { editor.announce("\(turn.displayAgent) finished.") }
        case .stopped: editor.announce("\(turn.displayAgent) stopped.")
        // A question is said when its card can answer, not when its turn ends (#114 W4).
        default: break
        }
    }

    /// The one observer of the answerable questions. It runs after everything that can change whether a card answers: a
    /// send or approval settling, a project sync, a session update, a connector check and a provider choice. It says each
    /// question once, the first time its card can answer, with its clip; one a later request closed at once is never said
    /// (#114 V8, W4, A2; #112).
    /// #114's words, naming the clip as the card's header does, so two clips' questions are told apart (r17 R11): "Claude
    /// asks about Clip 1: …". A question on the full take keeps "Claude asks: …".
    static func questionAnnouncement(agent: String, scopeLabel: String, question: String) -> String {
        scopeLabel == "All" ? "\(agent) asks: \(question)" : "\(agent) asks about \(scopeLabel): \(question)"
    }

    private func announceAnswerableQuestion() {
        guard holdsQuestionSpeech == 0 else { return }
        for card in answerableQuestions where announcedQuestions.insert(card.turn).inserted {
            let agent = turns.first { AgentChatSession.TurnKey($0) == card.turn }?.displayAgent ?? "Claude"
            editor.announce(Self.questionAnnouncement(agent: agent, scopeLabel: scopeLabel(card.scope), question: card.question.text))
        }
    }

    func keep(_ id: String) {
        if change("Keep turn", resolvesProposal: true, { try AgentTurns.keep($0, turnId: id, pinned: pinnedTurnIDs) }) {
            editor.announce("You kept 1 turn.")
        }
    }
    func keepAll() {
        let count = pendingCount
        if change("Keep all turns", resolvesProposal: true, { try AgentTurns.keepAll($0, pinned: pinnedTurnIDs) }) {
            editor.announce("You kept \(count) \(count == 1 ? "turn" : "turns").")
        }
    }

    func keepSafeReviewRows() {
        let count = safeReviewRows.count
        if change("Keep safe changes", { try AgentTurns.keepSafe($0, pinned: pinnedTurnIDs) }) { editor.announce("You kept \(count) changes.") }
    }

    func keepReviewRow(_ row: ReviewRow) {
        if change("Keep chat change", only: row.cursor, { try AgentTurns.keepChange($0, turnId: row.turnID, changeId: row.change.id, pinned: pinnedTurnIDs) }) {
            editor.announce("You kept \(row.change.label).")
        }
    }

    func keepAlternateRow(_ row: ReviewRow, alternateID: String) {
        if change("Keep version \(alternateID)", only: row.cursor, {
            try AgentTurns.chooseAlternate($0, turnId: row.turnID, changeId: row.change.id, alternateId: alternateID, pinned: pinnedTurnIDs)
        }) {
            editor.announce("You kept version \(alternateID) of \(row.change.label).")
        }
    }

    func redo(_ id: String, change changeID: String) {
        change("Redo chat change") { try AgentTurns.redo($0, turnId: id, changeId: changeID, pinned: pinnedTurnIDs) }
    }

    func redoReason(_ id: String, change changeID: String) -> String? {
        if let reason = publishReason(to: "change this proposal") { return reason }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        do { _ = try AgentTurns.redo(editor.project, turnId: id, changeId: changeID); return nil }
        catch AgentTurns.Refusal.conflict { return "You changed this since undoing it. Redo would replace your change." }
        catch AgentTurns.Refusal.unavailable(let reason) { return reason }
        catch { return "This change can't be redone from the chat." }
    }

    /// A card action on one change waits only for a request that could still publish over that change's clips; another clip's
    /// running turn doesn't block it (#110 under #112). Anything else waits for every running turn.
    func runningTurnBlocks(_ turnID: String, change changeID: String?) -> Bool {
        guard isRunning else { return false }
        guard let changeID, let session else { return true }
        return session.mayPublishOver(turnID: turnID, changeID: changeID)
    }

    func undoReason(_ id: String, change: String? = nil) -> String? {
        if let reason = publishReason(to: "undo a change", over: change.map { ProposalCursor(turnID: id, changeID: $0) }) { return reason }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        do { _ = try AgentTurns.planUndo(editor.project, turnId: id, changeId: change); return nil }
        catch { return reason(for: error) }
    }

    func undoTitle(_ id: String, change: String? = nil) -> String {
        guard let plan = try? AgentTurns.planUndo(editor.project, turnId: id, changeId: change), plan.requiresConfirmation else {
            return change == nil ? "Undo" : "✕"
        }
        return "Undo Both"
    }

    func undo(_ id: String, change changeID: String? = nil) {
        guard !runningTurnBlocks(id, change: changeID), editor.capabilities.edit else { return }
        do {
            let plan = try AgentTurns.planUndo(editor.project, turnId: id, changeId: changeID)
            if plan.requiresConfirmation { undoConfirmation = plan }
            else { applyUndo(plan) }
        } catch { postNotice(reason(for: error)) }
    }

    func handEditUndoReason(_ id: String, at index: Int, event: AgentTurn.Event) -> String? {
        if let reason = publishReason(to: "undo a change") { return reason }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        do { _ = try AgentTurns.undoHandEdit(editor.project, turnId: id, at: index, event: event); return nil }
        catch { return reason(for: error) }
    }

    func undoHandEdit(_ id: String, at index: Int, event: AgentTurn.Event) {
        if change("Undo \(event.undoName)", { try AgentTurns.undoHandEdit($0, turnId: id, at: index, event: event, pinned: pinnedTurnIDs) }) {
            editor.announce("You undid \(event.undoName).")
        }
    }

    func cancelUndo() { undoConfirmation = nil }

    /// Why an open Undo Both confirmation waits while a turn can still publish (#138); nil when it can commit.
    func undoConfirmReason(_ plan: AgentTurns.UndoPlan) -> String? {
        let only = plan.requiresConfirmation ? nil : plan.changeId.map { ProposalCursor(turnID: plan.turnId, changeID: $0) }
        if let reason = publishReason(to: "undo a change", over: only) { return reason }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        return nil
    }

    func applyUndo(_ plan: AgentTurns.UndoPlan) {
        // Final commit check (#138): keep an open Undo Both confirmation intact while a turn can publish.
        guard undoConfirmReason(plan) == nil else { return }
        // Every confirm checks the conflict again, whatever the shown plan said, and reopens with the new values.
        if let refreshed = try? AgentTurns.planUndo(editor.project, turnId: plan.turnId, changeId: plan.changeId),
           refreshed != plan {
            undoConfirmation = refreshed
            return
        }
        undoConfirmation = nil
        let turn = turns.first { $0.id == plan.turnId }
        let label = turn?.changes.first { $0.id == plan.changeId }?.label ?? "the turn"
        let only = plan.requiresConfirmation ? nil : plan.changeId.map { ProposalCursor(turnID: plan.turnId, changeID: $0) }
        if change("Undo chat change", resolvesProposal: plan.changeId == nil, only: only, { try AgentTurns.undo($0, plan: plan, confirmed: true, pinned: pinnedTurnIDs) }) {
            editor.announce("You undid \(label).")
        }
    }

    /// Every proposal edit, Keep, Undo and choosing a version included, waits while a turn can still publish over it (#114,
    /// #112). `only`: the one change this edit touches, which may change while other clips' turns run.
    @discardableResult private func change(_ name: String, resolvesProposal: Bool = false, only: ProposalCursor? = nil,
                                           _ apply: (Project) throws -> Project) -> Bool {
        guard publishReason(to: name, over: only) == nil, editor.capabilities.edit else { return false }
        do {
            let project = try apply(editor.project)
            if resolvesProposal { editor.resetAgentPreviewMode() }
            clearNotice()
            guard project != editor.project else { return false }
            update(project, name: name)
            return true
        }
        catch { postNotice(reason(for: error)); return false }
    }

    /// Rows the live session is running or resuming. Every edit this chat saves passes them to history retention,
    /// which never trims them (#112).
    var pinnedTurnIDs: Set<String> { session?.pinnedTurnIDs ?? [] }

    private func reason(for error: Error) -> String {
        if case AgentTurns.Refusal.threadFull = error { return AgentChatSession.chatFullReason }
        if case AgentTurns.Refusal.unavailable(let reason) = error { return reason }
        if case AgentTurns.Refusal.conflict(let reason) = error { return reason }
        return "This change can't be undone from the chat."
    }

    func clip(for change: AgentChange) -> ClipRange? {
        editor.project.edits.clips.first { clip in
            change.patch.contains { $0.path.contains("[id=\(clip.id)]") }
        }
    }

    static let proposalExportAspects: [AspectRatio] = [.landscape, .portrait]

    var exportTurn: AgentTurn? {
        guard let turn = turns.last, pendingCount > 0 else { return nil }
        let intent = turn.request.text.split { !$0.isLetter }.contains { $0.lowercased() == "export" }
        return intent ? turn : nil
    }

    private var proposalExportTarget: ExportTarget? {
        let candidates = Set(turns.filter(\.isPending).flatMap(\.changes).compactMap { clip(for: $0)?.id })
        if candidates.count == 1, let id = candidates.first { return .clip(id) }
        if editor.project.edits.clips.count == 1, let clip = editor.project.edits.clips.first { return .clip(clip.id) }
        return nil
    }

    var proposalExportReason: String? {
        // Export keeps every pending turn, so it waits like Keep All (#114).
        if let reason = publishReason(to: "export") { return reason }
        guard let target = proposalExportTarget else {
            if editor.exporting { return EditorModel.exportAlreadyRunningReason }
            if editor.exportJob.voxConvo.running { return EditorModel.voxConvoPostPendingReason }
            return "The export needs one clip."
        }
        return editor.exportStartReason(targets: [target], aspects: Self.proposalExportAspects)
    }

    func exportProposal() {
        guard exportTurn != nil, proposalExportReason == nil, let target = proposalExportTarget else { return }
        let count = pendingCount
        editor.beginExport(targets: [target], folder: editor.exportPanelFolder, aspects: Self.proposalExportAspects)
        if count > 0, pendingCount == 0 { editor.announce("You kept \(count) \(count == 1 ? "turn" : "turns").") }
    }

    func play(_ change: AgentChange?, in shell: WorkspaceShell) {
        let clip = change.flatMap(previewClip(for:)) ?? editor.activeClip
        if let clip { shell.choose(.clip(clip.id), byClick: false) }
        guard let timeline = editor.renderTimeline else { return }
        let affected = change.flatMap { affectedTime(for: $0, on: timeline) } ?? 0
        let start = max(0, affected - 1.25)
        editor.seekPreview(edited: start, source: timeline.sourceTime(start), on: timeline, stop: timeline.duration, play: true)
    }

    func playEffect(_ card: AgentEffectCard, in shell: WorkspaceShell) {
        let scope: ExportTarget = card.clipID.map(ExportTarget.clip) ?? .fullEdit
        guard editor.recordingRenderReason(for: scope) == nil, editor.playbackRecordingHold == nil,
              editor.capabilities.media,
              let live = AgentEffectCard.actionable(card, in: editor.project) else { return }
        if !shell.viewerShown { shell.toggleViewer() }
        if !shell.viewerPaneShown { shell.toggleViewerPane() }
        shell.choose(live.clipID.map(SidebarItem.clip) ?? .fullTake, byClick: false)
        editor.playEffectRange(clipID: live.clipID, start: live.start, end: live.end)
    }

    func keepEffect(_ card: AgentEffectCard) {
        change("Keep \(card.title)") { try AgentTurns.keepEffect(card, in: $0, pinned: pinnedTurnIDs) }
    }

    func undoEffect(_ card: AgentEffectCard) {
        undoEffects([card], name: "Undo \(card.title)")
    }

    func undoAllEffects(in turn: AgentTurn) {
        undoEffects(effectCards(for: turn).filter { $0.actionReason == nil }, name: "Undo all effects")
    }

    func effectUndoReason(_ cards: [AgentEffectCard]) -> String? {
        if let reason = publishReason(to: "change this proposal") { return reason }
        if !editor.capabilities.edit { return "This project can't be edited." }
        if cards.isEmpty { return "No effects from this turn can be undone." }
        if let blocked = cards.compactMap(\.actionReason).first { return blocked }
        do { _ = try AgentTurns.undoEffects(cards, in: editor.project); return nil }
        catch { return reason(for: error) }
    }

    func askAgain(for turn: AgentTurn, in shell: WorkspaceShell) {
        aim = turn.request.aim
        validateWordAim()
        validateMarkAim()
        shell.focusChat(for: editor, includeSelection: false)
    }

    func hasRetargetedEffect(_ card: AgentEffectCard) -> Bool {
        retargetedEffectKeys.contains("\(card.turnID):\(card.path)")
    }

    func markEffectRetargeted(_ card: AgentEffectCard) {
        retargetedEffectKeys.insert("\(card.turnID):\(card.path)")
    }

    private func undoEffects(_ cards: [AgentEffectCard], name: String) {
        guard let first = cards.first else { return }
        if let adjusting = effectAdjustment, cards.contains(where: { $0.turnID == adjusting.turnID && $0.path == adjusting.path }) {
            endEffectAdjustment()
        }
        let before = editor.project
        if change(name, { try AgentTurns.undoEffects(cards, in: $0, pinned: pinnedTurnIDs) }) {
            effectEditRedo = (turnID: first.turnID, from: editor.project, to: before)
        }
    }

    private static func sameProjectIgnoringScope(_ lhs: Project, _ rhs: Project) -> Bool {
        var a = lhs, b = rhs
        a.edits.activeClipId = nil
        b.edits.activeClipId = nil
        return a == b
    }

    var canRedoEffectUndo: Bool {
        _ = editor.projectRevision
        guard !turnCanPublish, editor.capabilities.edit, let redo = effectEditRedo else { return false }
        return Self.sameProjectIgnoringScope(redo.from, editor.project)
    }

    func canRedoEffectUndo(for turnID: String) -> Bool {
        canRedoEffectUndo && effectEditRedo?.turnID == turnID
    }

    func redoEffectUndo() {
        guard canRedoEffectUndo, let snapshot = effectEditRedo else { return }
        effectEditRedo = nil
        var restored = snapshot.to
        let currentScope = editor.project.edits.activeClipId
        if currentScope == nil || restored.edits.clips.contains(where: { $0.id == currentScope }) {
            restored.edits.activeClipId = currentScope
        }
        change("Redo effects") { _ in restored }
    }

    private func previewClip(for change: AgentChange) -> ClipRange? {
        if let clip = clip(for: change) { return clip }
        let project = editor.project
        let id = project.clipEffects.first { change.touches("/clipEffects", id: $0.id) }?.clipId
            ?? project.motionCues.first { change.touches("/motionCues", id: $0.id) }?.clipID
            ?? project.music.first { change.touches("/music", id: $0.id) }?.clipId
        return project.edits.clips.first { $0.id == id }
    }

    func affectedSpeech(for change: AgentChange) -> [(source: Double, wordID: String?)] {
        let wordIDs = change.changedIDs(at: "/edits/cutWordIds").union(change.changedCorrectionIDs)
        let pauseIDs = change.changedIDs(at: "/edits/cutPauseIds")
        let wordAnchors: [(Double, String?)] = wordIDs.compactMap(editor.index).sorted().map { index in
            (editor.words[index].start, editor.words[index].id)
        }
        let pauseAnchors: [(Double, String?)] = editor.pauses.filter { pauseIDs.contains($0.id) }.map { pause in
            let index = pause.afterIndex + 1
            return (pause.start, editor.words.indices.contains(index) ? editor.words[index].id : nil)
        }
        return wordAnchors + pauseAnchors
    }

    func affectedTime(for change: AgentChange, on timeline: RenderTimeline) -> Double? {
        var candidates = affectedSpeech(for: change).map { timeline.mapTime($0.source) }
        if let plan = editor.plan {
            let scope = editor.itemEditScope
            let project = editor.project
            let items = TimelineItems.layout(project: project, plan: plan, scope: scope, axis: .edited).items
            let itemStarts = items.filter { change.touchesItem($0.id, scope: scope, project: project) }
                .compactMap { $0.editedIntervals.first?.start }
            let base = RenderTimeline.legacy(plan)
            candidates += itemStarts.map { base.seekTime($0, on: timeline) }
        }
        return candidates.min()
    }

    func follow(_ link: AgentTurn.Link, in shell: WorkspaceShell) {
        if link.panel == "rewrite" {
            guard let session = editor.openRewrite, session.isOpen,
                  editor.setScope(session.project.edits.activeClipId) else { return }
            if !shell.viewerShown { shell.toggleViewer() }
            shell.choosePanelJob(session.task.job, for: editor)
            return
        }
        // A link never deletes a finished recording or cuts into a capture (review 3c): while Context demo can't take it, the
        // panel comes forward with the reason and nothing else changes, before any clip is chosen or the playhead moves.
        if link.panel == "contextDemo", let session = editor.contextDemoSession, session.phase != .closed,
           session.refusesChatLink() != nil {
            editor.openContextDemoJob()
            return
        }
        let clip = link.target.flatMap { id in
            editor.project.edits.clips.first { $0.id == id || $0.parts?.contains(where: { $0.id == id }) == true }
        }
        if let clip { shell.choose(.clip(clip.id), byClick: false) }
        let clock = ProjectClock.build(editor.project)
        if let target = link.target {
            let part = clip?.parts?.first { $0.id == target }
            let wordID = part?.startWordId ?? target
            if let word = clock.words.first(where: { $0.id == wordID }) {
                editor.selectedStoryPartID = part?.id
                editor.selectedWordIDs = [word.id]
                if clock.regions.count > 1, let recording = clock.region(of: word.id) {
                    editor.chooseRecordingTranscript(.recording(recording.key), scrollTo: word.id)
                } else {
                    editor.outlineScrollWordID = word.id
                    editor.scopeScrollRevision += 1
                }
                editor.seek(source: word.start)
            } else if clock.regions.contains(where: { $0.key == target }) {
                editor.chooseRecordingTranscript(.recording(target))
            }
        }
        switch link.panel {
        case "captions": shell.choosePanelJob(.captions, for: editor)
        case "music": shell.showMusic(for: editor)
        case "export": editor.presentExport(clipIDs: clip.map { [$0.id] })
        case "settingsAI": openVoxClipSettings(pane: "ai")
        case "outline": shell.layout.explorerVisible = true
        case "contextDemo": followContextDemo(link, in: shell)
        default: break
        }
    }

    /// Opens Context demo with the chat's address and range filled in (spec/agent-chat-proposals.md, "Open Context Demo"): the
    /// playhead moves to the range's start so the creator sees it. Nothing loads, records or asks for permission until the
    /// creator presses the panel's own buttons.
    private func followContextDemo(_ link: AgentTurn.Link, in shell: WorkspaceShell) {
        // The target is an exact clip ID: a removed clip is a reason in the panel, never the full take. A range with no
        // target is on the full take's clock, so Full Take opens.
        if link.target == nil, link.start != nil { shell.choose(.fullTake, byClick: false) }
        editor.openContextDemoJob()
        guard let session = editor.contextDemoSession else { return }
        // The address fills in only while this session knows the creator gave it (review 3c); a link read back from a
        // file, perhaps saved by someone else, asks for a paste instead.
        // Times on a clock nobody knows show with the reason beside Use the playhead: no Full Take switch and no seek.
        let unknown = link.unknownClockRange
        session.fillFromChat(address: link.addressFromCreator ? link.url : nil, clipID: link.target, start: link.start ?? unknown?.lowerBound,
                             end: link.end ?? unknown?.upperBound, source: link.source.flatMap(ContextDemoSession.StartingPoint.init(rawValue:)),
                             asksForAddress: link.url != nil && !link.addressFromCreator, clockKnown: unknown == nil)
        if let start = link.start, session.chatProblem == nil,
           let scoped = try? RenderCallerInputs.timeline(project: editor.project, clipID: link.target) {
            editor.seek(source: scoped.sourceTime(start))
        }
    }

    func refreshOfferPrerequisites() async {
        guard !TestProcess.isRunning, !closed,
              turns.contains(where: { $0.offers.contains(where: { [.generateMusic, .revoice].contains($0.kind) && $0.state == .offered }) }) else { return }
        hasMusicKey = await editor.app.providerKeyStore.hasKey(for: "elevenlabs")
        if editor.app.voiceLabRewriteEnabled, turns.contains(where: { $0.offers.contains { $0.kind == .revoice && $0.state == .offered } }) {
            await editor.app.voiceLabSession.load(recover: false)
        }
    }

    func offerReason(_ offer: AgentTurn.Offer, ignoringCap: Bool = false) -> String? {
        if offer.state != .offered { return offer.state.rawValue.capitalized }
        if !editor.capabilities.edit { return "This project can't be edited." }
        if let reason = publishReason(to: "open this offer") { return reason }
        if !editor.project.edits.clips.contains(where: { $0.id == offer.target }) { return "The clip for this offer isn't here anymore." }
        if offer.kind == .generateMusic, hasMusicKey == false { return "Add an ElevenLabs key to make an original track." }
        if offer.kind == .generateMusic, editor.musicPanel.isBusy { return "Finish the current music task first." }
        if !ignoringCap, let left = capLeft, let cap = spendCap, topUp(for: offer) != nil {
            return "\(EditorModel.makeItDollars(left)) is left of this video's \(EditorModel.makeItDollars(cap)) cap. The free track stays."
        }
        return nil
    }

    func topUp(for offer: AgentTurn.Offer) -> Decimal? {
        let left = capLeft.map { $0 + (allowedTopUps[offer.id] ?? 0) }
        return AgentOffers.presentation(offer, capLeft: left).topUpUSD
    }

    func approveTopUp(for offer: AgentTurn.Offer, amount: Decimal, in shell: WorkspaceShell) {
        guard offerReason(offer, ignoringCap: true) == nil, amount == topUp(for: offer) else { return }
        allowedTopUps[offer.id, default: 0] += amount
        openOffer(offer, in: shell)
    }

    func openOffer(_ offer: AgentTurn.Offer, in window: WorkspaceShell? = nil) {
        if let row = reviewRows.first(where: { $0.change.alternates?.contains { $0.offerId == offer.id } == true }),
           let version = row.change.alternates?.first(where: { $0.offerId == offer.id }) {
            openReviewRow(row)
            selectChangeAlternate(row, id: version.id)
            return
        }
        guard offerReason(offer) == nil else { return }
        guard let clip = offer.target.flatMap({ id in editor.project.edits.clips.first { $0.id == id } }) else { return }
        let shell = window ?? editor.app.shell
        shell.choose(.clip(clip.id), byClick: false)
        switch offer.kind {
        case .generateMusic:
            editor.musicPanel.syncScope(model: editor)
            if let brief = offer.brief { editor.musicPanel.prompt = brief }
            shell.showMusic(for: editor)
            musicOffer = offer
            editor.musicPanel.priceGeneration(model: editor)
        case .revoice, .lipSync: openVoiceOffer(offer, clip: clip, in: shell)
        case .illustration:
            editor.selectedWordIDs = Set(offer.words ?? [clip.startWordId, clip.endWordId])
            editor.openGeneratedIllustrationReview(offerID: offer.id)
        case .makeItPostable:
            guard turns.lazy.flatMap(\.offers).first(where: { $0.id == offer.id }) == offer,
                  editor.canMakeItPostable(clip.id), let quote = Decimal(string: offer.quoteUSD),
                  let purchase = reservePurchase(offer.id, amount: quote) else { return }
            editor.launchMakeIt(clip.id, beginsGroup: true, approvedCap: quote) { [weak self] run in
                defer { purchase.release() }
                guard run.spent > 0 else { return }
                let music = run.paidMusic.last(where: { $0.source == .generated })
                let usedExtra = purchase.capture(run.spent)
                self?.recordPurchase(offerID: offer.id, assetID: music?.id ?? run.clipID, title: offer.label, usd: run.spent, usedExtra: usedExtra)
            }
        }
    }

    private func openVoiceOffer(_ offer: AgentTurn.Offer, clip: ClipRange, in shell: WorkspaceShell) {
        let wordIDs = Set(offer.words ?? [])
        let positions = wordIDs.compactMap(editor.index)
        guard positions.count == wordIDs.count, let first = positions.min(), let last = positions.max(),
              clip.playPartIndices(in: editor.words)?.contains(where: { $0.contains(first) && $0.contains(last) }) == true,
              Set(editor.words[first...last].filter { $0.kind == .word }.map(\.id)) == wordIDs else {
            editor.announce("Choose a continuous selection of words in the clip to open Rewrite.")
            return
        }
        let scope = RewriteScope.selection(first...last)
        if let reason = editor.storyRewriteReason(for: scope) { editor.announce(reason); return }
        if let open = editor.openRewrite, open.asksBeforeClosing || open.hasUnusedPaidWork {
            editor.announce("Finish the current Rewrite before opening this offer.")
            return
        }
        guard !editor.transcription.isRunning else { return }
        let envelope = editor.waveform.map { AudioEnvelope(sampleRate: Double(editor.project.media.source.audio?.sampleRate ?? 48_000), levels: $0.fine) }
        let session = RewriteSession(editor: editor, scope: scope, envelope: envelope, connector: nil, forClipID: clip.id)
        let reply = offer.brief ?? session.source.filter { $0.kind == .word }.map(\.text).joined(separator: " ")
        guard (try? session.receivePassage(reply)) != nil, editor.closeRewrite(returnFocus: false) else { return }
        editor.selectedWordIDs = wordIDs
        session.chatOfferBlockReason = { [weak self] in self?.openOfferReason }
        session.reserveChatPurchase = { [weak self] amount in
            if let reason = self?.openOfferReason { throw ClipTakePlan.Failure.chatTurnRunning(reason) }
            guard let purchase = self?.reservePurchase(offer.id, amount: amount) else { throw ClipTakePlan.Failure.chatSpendingCap }
            return purchase
        }
        session.onChatPurchase = { [weak self] assetID, usd, usedExtra in
            self?.recordPurchase(offerID: offer.id, assetID: assetID, title: offer.label, usd: usd, usedExtra: usedExtra, continuing: true)
        }
        session.onChatPurchaseAsset = { [weak self] assetID in self?.attachPurchase(offerID: offer.id, assetID: assetID) }
        editor.openRewrite = session
        session.showReplyInTranscript()
        session.showProposal()
        if !shell.viewerShown { shell.toggleViewer() }
        shell.choosePanelJob(.rewrite, for: editor)
        editor.transcriptRevision += 1
    }

    /// Why an already-opened priced offer cannot be approved or reserve spend while a turn can publish (#138).
    var openOfferReason: String? { purchasesHeld ? EditorModel.chatLeavingReason : publishReason(to: "approve this offer") }

    func musicQuoteReason(_ candidate: MusicCandidate) -> String? {
        guard let offer = matchingMusicOffer, candidate.source == .generated else { return nil }
        if let reason = openOfferReason { return reason }
        guard let quote = Decimal(string: offer.quoteUSD), let price = candidate.estimate?.usd, price <= quote,
              price <= editor.videoSpendBudget.remaining + (allowedTopUps[offer.id] ?? 0) else {
            return "The price changed. The free track stays. Ask Chat for a new offer."
        }
        return nil
    }

    var matchingMusicOffer: AgentTurn.Offer? {
        guard let offer = musicOffer, offer.target == editor.renderedActiveClipID,
              offer.brief == nil || offer.brief == editor.musicPanel.prompt else { return nil }
        return offer
    }

    func reservePurchase(_ offerID: String, amount: Decimal) -> MakeItBudget.Purchase? {
        // Final commit check (#138): an already-opened offer never reserves spend while a turn can publish. A paid version
        // reserves its own.
        guard !isRunning, generatingOfferID == nil || generatingOfferID == offerID, !purchasesHeld else { return nil }
        return editor.videoSpendBudget.reservePurchase(amount, extra: allowedTopUps[offerID] ?? 0)
    }

    func recordMusicPurchase(_ offer: AgentTurn.Offer, assetID: String?, title: String, price: Decimal, usedExtra: Decimal) {
        if musicOffer?.id == offer.id { musicOffer = nil }
        recordPurchase(offerID: offer.id, assetID: assetID, title: title, usd: price, usedExtra: usedExtra)
    }

    /// A paid request sent for this chat from outside it, such as a learning's Approve, until it is captured or ends (r24 D3).
    struct PendingCharge: Sendable {
        let dispatch: AgentSkillDraft.Dispatch
        /// Captures the charge and records its receipt on this chat's project.
        let capture: @MainActor () -> Void
        /// The request was withdrawn before it went out: nothing was charged.
        let withdrawn: @MainActor () -> Void
        var skillDraft = false
    }
    @ObservationIgnored private var pendingCharges: [UUID: PendingCharge] = [:]
    private var purchaseHolds = 0
    /// The project's leave, or a quit, is being decided: nothing new is bought until `resumePurchases`.
    var purchasesHeld: Bool { purchaseHolds > 0 }
    func holdPurchases() { purchaseHolds += 1 }
    func resumePurchases() { purchaseHolds = max(0, purchaseHolds - 1) }

    /// The boundary every leave goes through while the project can still be written: Close Project, a switch, the window's
    /// close and Quit. It ends once every charge has its receipt, a paid version's audio is stored and a paid skill draft is
    /// saved. Each of them ends by itself: its reply, its failure, its timeout or Stop. Hold purchases first.
    func settleForLeave() async {
        await settleChargesAsync()
        if generatingOfferID != nil { await paidVersions.settleForLeave() }
        await paidSkillDraft?.value
    }

    /// Holds `charge` until it settles; the close settles it if the chat closes first. Nil once the chat closed: nothing may
    /// be sent for it.
    func holdCharge(_ charge: PendingCharge) -> UUID? {
        guard !closed, !editor.isLeaving, !purchasesHeld else { return nil }
        let id = UUID()
        pendingCharges[id] = charge
        return id
    }

    func releaseCharge(_ id: UUID) { pendingCharges[id] = nil }

    func settleChargesAsync() async {
        holdPurchases()
        defer { resumePurchases() }
        let charges = pendingCharges.values
        pendingCharges.removeAll()
        for charge in charges {
            if await charge.dispatch.settleForLeave() { charge.withdrawn() } else { charge.capture() }
        }
    }

    func settleCharges() {
        let charges = pendingCharges.values
        pendingCharges.removeAll()
        for charge in charges {
            if charge.dispatch.withdraw() || charge.dispatch.wasWithdrawn { charge.withdrawn() }
            else if charge.dispatch.wasSent || charge.skillDraft { charge.capture() }
            else {
                charge.dispatch.requestWithdraw { withdrawn in
                    Task { @MainActor in
                        if withdrawn { charge.withdrawn() } else { charge.capture() }
                    }
                }
            }
        }
    }

    func recordPurchase(offerID: String, assetID: String?, title: String, usd: Decimal, usedExtra: Decimal = 0, continuing: Bool = false,
                        at time: Date = Date()) {
        // A closed chat's editor may be gone; its receipts were settled when it closed (r24 D3).
        guard !closed else { return }
        // Matched by the offer's stable ID, also after its version was withdrawn (#114 S8). An offer that is gone can't take the
        // receipt, so the history does: money spent always counts.
        let project = AgentOffers.recordPurchase(editor.project, offerID: offerID, assetID: assetID, title: title, usd: usd,
                                                 at: time, continuing: continuing)
            ?? AgentTurns.recordCharge(.init(kind: .bought, undoName: "$" + NSDecimalNumber(decimal: usd).stringValue, target: title, at: time),
                                       sourceTurnId: turns.first { $0.offers.contains { $0.id == offerID } }?.id, in: editor.project, mode: mode)
        let extra = allowedTopUps[offerID] ?? 0
        allowedTopUps[offerID] = continuing && extra > usedExtra ? extra - usedExtra : nil
        // A receipt needs no recording (r25 E1): when the whole change can't be written, the receipt still is.
        if generatingOfferID == offerID {
            if !saveVersion(project, name: "Record chat purchase") { editor.mergeChatRows(of: project, name: "Record chat purchase") }
        } else if update(project, name: "Record chat purchase") == nil { editor.mergeChatRows(of: project, name: "Record chat purchase") }
    }

    /// A paid learning request, recorded when it is sent as a purchase on the turn that offered the rule, else on the latest
    /// history row, never on a queued request (#112), so a reopened editor still counts it against this video's cap.
    /// Why a priced action can't run: the chat has nowhere durable for its receipt (#112). Nil when it has.
    /// A project that is leaving has nowhere either.
    var receiptRoomReason: String? {
        if purchasesHeld { return EditorModel.chatLeavingReason }
        return AgentTurns.hasReceiptRoom(editor.project) ? nil : AgentChatSession.chatFullReason
    }

    /// Writes a learning's receipt into `project`, this chat's own (r25 E2). Once the project is leaving or closed, or for
    /// any other project, nothing is written: the leave boundary already settled every charge this chat held.
    func recordLearningCharge(project: String, turnID: String, skill: String, usd: Decimal) {
        recordCharge(project: project, turnID: turnID, label: "Learning for \(skill)", usd: usd)
    }

    private func recordCharge(project: String, turnID: String, label: String, usd: Decimal) {
        guard !closed, !editor.isLeaving, project == learningProject else { return }
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$" + NSDecimalNumber(decimal: usd).stringValue,
                                      target: label, at: Date())
        let charged = AgentTurns.recordCharge(receipt, sourceTurnId: turnID, in: editor.project, mode: mode)
        // A receipt needs no recording (r25 E1): when the whole change can't be written, the receipt still is.
        if update(charged, name: "Record chat purchase") == nil { editor.mergeChatRows(of: charged, name: "Record chat purchase") }
    }

    func attachPurchase(offerID: String, assetID: String) {
        guard !closed, let project = AgentOffers.attachPurchase(editor.project, offerID: offerID, assetID: assetID) else { return }
        // Kept like its receipt: when the whole change can't be written, the bought offer and its audio still are.
        if generatingOfferID == offerID {
            if !saveVersion(project, name: "Attach chat purchase") { editor.mergeChatRows(of: project, name: "Attach chat purchase") }
        } else if update(project, name: "Attach chat purchase") == nil { editor.mergeChatRows(of: project, name: "Attach chat purchase") }
    }
}

private extension AgentChatSession.Status {
    var isApprovalRequired: Bool { if case .approvalRequired = self { true } else { false } }
}
