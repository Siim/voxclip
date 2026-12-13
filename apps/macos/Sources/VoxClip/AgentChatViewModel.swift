import AppKit
import Foundation
import Observation
import VoxClipCore
import VoxClipMedia

@MainActor @Observable final class AgentChatViewModel {
    static let runningEditReason = "Stop the running turn to change this proposal."

    enum ReviewTab: Hashable { case chat, changes }
    var reviewTab: ReviewTab = .chat

    enum Steps: String, CaseIterable {
        case show = "Show", hideSuccessful = "Hide successful", hide = "Hide"
    }

    struct Mention {
        let label: String
        let context: AgentTurn.Context
    }

    unowned let editor: EditorModel
    private(set) var status: AgentChatSession.Status = .idle
    private(set) var activity = AgentChatActivity.idle()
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
    var reviewDoneOpen = false
    private(set) var notice: String?
    private(set) var chosenMode: AgentThread.Mode = .propose
    private static let missingWordsNotice = "The words you pointed at are gone. Aiming at the clip."
    static let markCutNotice = AgentChatSession.markCutReason
    /// While the chat is busy its agent is pinned (#112): the picker and every action that changes the agent wait.
    static let agentRunningReason = "Stop or finish the running requests to change the agent."
    static let agentQuestionReason = "Answer or stop the open question to change the agent."
    static let pictureUnavailableNotice = "Picture not available, so Claude gets the mark’s position."
    static let picturesCappedNotice = "Only \(AgentChatSession.maxMarkPictures) pictures go at once, so Claude gets the other marks’ positions."
    private var aimNotice: Bool { notice == Self.missingWordsNotice || notice == Self.markCutNotice }
    var aim: AgentAim? {
        didSet {
            if aim != oldValue, aimNotice { notice = nil }
            releaseTakenIfCleared()
        }
    }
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
        if let image = await frameMarks.image(for: placed, recapture: recapture) { return image }
        notice = Self.pictureUnavailableNotice
        return nil
    }
    var draftSelection: NSRange?
    private(set) var timeInsertionRevision = 0
    var draft = "" {
        didSet {
            guard draft != oldValue else { return }
            releaseTakenIfCleared()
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
    private(set) var chosenSkill: ResolvedSkill? { didSet { releaseTakenIfCleared() } }
    private(set) var skillDraftTurn: String?
    private(set) var skillDraftError: String?
    private(set) var skillDraftQuote: AgentSkillDraft.Prepared?
    private(set) var skillDraftBusy = false
    @ObservationIgnored private var skillDraftTask: Task<Void, Never>?
    private(set) var chosenStyleKit: StyleKit? { didSet { releaseTakenIfCleared() } }
    private(set) var attachments: [AgentTurn.Context] = [] { didSet { releaseTakenIfCleared() } }
    @ObservationIgnored private var selectionAttachments: [AgentTurn.Context] = []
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
    private var musicOffer: AgentTurn.Offer?
    private(set) var hasMusicKey: Bool?
    /// The chat's one session (#112): made when the chat attaches and never replaced, only closed with the chat.
    @ObservationIgnored private var session: AgentChatSession?
    @ObservationIgnored private var syncedSessionProjectRevision: UInt64 = 0

    init(editor: EditorModel) {
        self.editor = editor
        learningProject = editor.project.id
        editor.app.registerChat(self, project: learningProject)
        attachSession()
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
        guard let connector = ConnectorID(rawValue: id), let provider = editor.app.providers.first(where: { $0.id == id }) else {
            return .unavailable("\(Self.connectorName(id)) · \(model) isn’t available now.")
        }
        let shown = editor.app.effectiveModel(for: provider) == model ? editor.app.harnessModelName(provider) : model
        let binding = requestBinding(for: id, model: model) ?? AgentChatBinding(
            connectorID: connector, model: model, cliPath: editor.app.string("llm.cliPath.\(provider.id)"),
            baseURL: editor.app.string("llm.baseUrl.\(provider.id)", fallback: provider.baseUrl ?? ""),
            effort: provider.decisionEffort ?? .high, estimatedUSD: Self.estimate(model: model), billing: billing(provider), defaultMode: mode)
        switch connector {
        case .ollama, .lmstudio, .appleFoundation: return .ready(binding)
        case .claudeCode, .codex:
            guard let signIn = editor.app.cliSignIn(connector) else {
                return .unavailable("Select \(provider.choiceName) · \(shown) in the chat to check how it’s signed in.")
            }
            if signIn != .apiKey { return .ready(binding) }
        default: break
        }
        return keyApproved(binding) ? .ready(binding) : .needsApproval(binding)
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

    /// The inline Allow on a priced action's own row (#112): this thread allows that exact binding, and nothing else. When
    /// the banner held the thread for the same binding and the agent changed since, the hold ends as Not Now ends it and the
    /// reason shows on the row.
    func allowPriced(id: String, model: String) async {
        guard case .needsApproval(let binding) = pricedBinding(for: id, model: model), let session else { return }
        let refusal = session.allow(binding)
        allowRefusal = refusal.map { (key: binding.key, reason: $0) }
    }

    /// The reason a row's Allow ended the banner's hold instead of releasing it (#112), for the row with that binding.
    private(set) var allowRefusal: (key: String, reason: String)?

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
        return sending > 0 && !status.isApprovalRequired && openQuestions.isEmpty
    }
    /// The composer's Stop is there whenever the chat is busy (#112), an open question alone included.
    var stopAvailable: Bool { isRunning || busy }

    func elapsedTime(at time: Date = Date()) -> TimeInterval {
        activity.startedAt.map { max(0, (activity.endedAt ?? time).timeIntervalSince($0)) } ?? 0
    }

    var currentStepLabel: String? {
        guard let step = activity.activeStep else { return nil }
        let label = stepLabels[step.labelKey] ?? "Working"
        let clips = editor.project.edits.clips
        let target = step.targetClipID.flatMap { id -> String? in
            guard let clip = clips.first(where: { $0.id == id }) else { return nil }
            return clip.title.flatMap { $0.isEmpty ? nil : $0 } ?? editor.clipNumber(id).map { "Clip \($0)" }
        } ?? "the edit"
        return label.replacingOccurrences(of: "{target}", with: target)
    }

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
        let nowBusy = session?.isBusy ?? false
        if busy != nowBusy { busy = nowBusy }
        let pinned = nowBusy ? session?.binding : nil
        if pinnedBinding != pinned { pinnedBinding = pinned }
        noteBillingCheck()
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

    /// The billing the agent label shows (#112). While busy: the pinned binding's, as its latest check found it. While idle:
    /// the picker's own probe label, unless a check of this same binding ran since that probe last changed; a newer probe
    /// always wins, and billing never changes what the gates compare.
    private func shownBilling(_ shown: ProviderChoice) -> String {
        if busy, let pinned = session?.binding ?? pinnedBinding {
            if let check = session?.checkedBilling, check.key == pinned.key { return check.label }
            return pinned.billing
        }
        let probe = billing(shown)
        noteBillingCheck()
        if let seen = billingCheck, let binding = gateBinding, seen.check.key == binding.key, seen.probe == probe {
            return seen.check.label
        }
        return probe
    }

    /// The latest billing check this chat saw, and what the picker's probe said when it saw it.
    @ObservationIgnored private var billingCheck: (check: AgentChatSession.CheckedBilling, probe: String)?

    private func noteBillingCheck() {
        guard let check = session?.checkedBilling, check != billingCheck?.check else { return }
        let probe = editor.app.providers.first { $0.id == check.connector.rawValue }
        billingCheck = (check, probe.map(billing) ?? "")
    }

    /// Why the agent can't change now (#112): the picker and the fix actions that change the agent wait while the chat is
    /// busy. Held work (waiting for approval or for Run on) doesn't lock them.
    var agentChangeReason: String? {
        guard busy else { return nil }
        return openQuestions.isEmpty ? Self.agentRunningReason : Self.agentQuestionReason
    }

    /// The binding the chat would start on now, or why it can't (#112): no agent chosen, one chat doesn't support, or a
    /// local server on another machine. Read by the session only at its idle → busy edge.
    func currentBinding() -> Result<(AgentChatBinding, ProviderChoice), ProvisionRefusal> {
        guard let provider else { return .failure(.init(reason: Self.noAgentReason)) }
        guard Self.supports(provider), let id = ConnectorID(rawValue: provider.id) else {
            return .failure(.init(reason: unsupportedReason(provider)))
        }
        if let reason = localChatReason(provider) { return .failure(.init(reason: reason)) }
        let model = editor.app.effectiveModel(for: provider)
        let binding = AgentChatBinding(connectorID: id, model: model, cliPath: editor.app.string("llm.cliPath.\(provider.id)"),
                                       baseURL: editor.app.string("llm.baseUrl.\(provider.id)", fallback: provider.baseUrl ?? ""),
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
        guard !closed, !skillDraftBusy, skillDraftPriceReason == nil, let prepared = skillDraftQuote,
              let amount = prepared.maximumUSD, let hold = editor.videoSpendBudget.reservePurchase(amount, extra: 0) else { return }
        skillDraftQuote = nil
        skillDraftBusy = true
        skillDraftTask = Task { [weak self] in
            guard let self else { hold.release(); return }
            var captured = false
            let capture: @MainActor @Sendable () -> Void = {
                guard !captured else { return }
                captured = true
                _ = hold.capture(amount)
            }
            let dispatch = AgentSkillDraft.Dispatch { Task { @MainActor in capture() } }
            defer {
                if dispatch.wasSent { capture() }
                hold.release()
                skillDraftBusy = false
                skillDraftTask = nil
            }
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
        let markdown = try await prepared.send(approved: approved, approvedIn: session, dispatch: dispatch)
        try Task.checkCancellation()
        guard !closed, let shared = editor.app.shared else { return }
        let store = SkillEditorStore(shared: shared.root, data: editor.app.locations.root)
        _ = try store.validate(markdown)
        editor.app.skillsSettings.load(store)
        editor.app.skillsSettings.openDraft(markdown)
        editor.app.settingsPane = "skills"
        skillDraftTurn = nil
        showSkillSettings()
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
        if isRunning { return "Stop the running turn to change this setting." }
        if status.isApprovalRequired { return "Answer the key approval first." }
        return nil
    }

    func providerReason(_ provider: ProviderChoice) -> String? {
        // The busy period's agent is pinned until it ends (#112); held work doesn't lock the picker.
        agentChangeReason ?? localChatReason(provider)
            ?? editor.app.detectedConnectorStatus[provider.id].flatMap { connectorReason($0, provider: provider) }
    }

    /// Before detection a CLI's billing is unknown, never assumed to be its plan (#112).
    func billing(_ provider: ProviderChoice) -> String {
        guard let connector = ConnectorID(rawValue: provider.id) else { return "" }
        return AgentChatBinding.billingLabel(connector, signIn: editor.app.cliSignIn(connector))
    }

    func refreshProviders(all: Bool = false) async {
        guard !TestProcess.isRunning, !closed else { return }
        let app = editor.app
        for provider in all ? providers : [provider].compactMap({ $0 }) {
            if Task.isCancelled || closed { return }
            let result = await app.connectorStatus(provider)
            guard !closed else { return }
            if result == .ready, provider.id == self.provider?.id, case .unavailable = status { status = .idle }
        }
    }

    var disabledReason: String? {
        if editor.projectSwitchLocked { return "Wait for the project switch to finish." }
        if status.isApprovalRequired { return "Approve this key for the thread to send." }
        guard editor.capabilities.writable else {
            return "This project opened read-only, so the chat can't change it. Save a copy to edit."
        }
        guard shownProvider != nil else { return Self.noAgentReason }
        if let connectorDisabledReason { return connectorDisabledReason }
        if let transcription { return "The chat starts when \(transcription.label) is transcribed · \(transcription.percent)%." }
        if !editor.capabilities.edit { return "Locate the recording to chat. Your edits are all here." }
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
        if let status = editor.app.detectedConnectorStatus[provider.id], let reason = connectorReason(status, provider: provider) { return reason }
        if case .unavailable(let status) = self.status, unavailableIsCurrent { return connectorReason(status, provider: provider) }
        return nil
    }

    /// Whether the last check's Unavailable status was about the agent the chat would use now.
    private var unavailableIsCurrent: Bool {
        // Keys only: billing isn't part of the key, so a check that changed it still gates on its own agent (#112).
        guard let checked = session?.lastBinding else { return true }
        if let pinnedBinding { return checked.key == pinnedBinding.key }
        guard case .success(let (binding, _)) = currentBinding() else { return false }
        return checked.key == binding.key
    }

    static func supports(_ provider: ProviderChoice) -> Bool {
        [ConnectorID.claudeCode, .codex, .anthropic, .openai, .ollama, .lmstudio].contains { $0.rawValue == provider.id }
    }

    private func localChatReason(_ provider: ProviderChoice) -> String? {
        editor.app.localServerHost(provider) == nil ? nil : "For chat, use a server on this Mac or choose another connector."
    }

    func connectorReason(_ status: ConnectorStatus, provider: ProviderChoice) -> String? {
        switch status {
        case .ready: nil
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
                notice = binding?.notice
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
        validateWordAim()
        validateMarkAim()
        session?.updateProject(editor.project)
        if effectAdjustment != nil && adjustingEffectCard == nil { endEffectAdjustment() }
    }

    private func validateWordAim() {
        guard let aim, aim.kind == .words else { return }
        if let available = editor.chatWordAim(aim.wordIds ?? []), available.recordingKey == aim.recordingKey { return }
        self.aim = nil
        notice = Self.missingWordsNotice
    }

    /// A mark follows its source frame on the clip clock; a trim or delete that cuts the frame drops it (ADR-R48).
    private func validateMarkAim() {
        guard let aim, aim.kind == .mark else { return }
        if let placed = aim.resolvingMark(in: editor.project) {
            if placed != aim { self.aim = placed }
            return
        }
        self.aim = nil
        notice = Self.markCutNotice
    }

    func resetOnReload() {
        // The reloaded file's saved queue replaces the one in memory, matched by ID (#112).
        session?.reloadProject(editor.project)
        endEffectAdjustment()
        effectEditRedo = nil
        retargetedEffectKeys.removeAll()
    }

    func clearEffectEditRedo() {
        effectEditRedo = nil
    }

    /// Returns true once the request is accepted. `handBack` names the entry the composer took back, key and generation
    /// (#112): it leaves the notice the moment the chat accepts the send, and a refusal replaces its own entry.
    @discardableResult
    func send(_ text: String, steer: Bool = false, context: [AgentTurn.Context] = [], aim: AgentAim? = nil, skill: ResolvedSkill? = nil,
              preserveWhitespace: Bool = false, styleKit: StyleKit? = nil, startsNewTurn: Bool = false,
              handBack taken: NotSentEntry? = nil, onAccepted: () -> Void = {}) async -> Bool {
        let text = preserveWhitespace ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !text.isEmpty, disabledReason == nil, let session else { return false }
        syncProject()
        // The transient line clears; what wasn't sent has its own region and stays (#112).
        if !aimNotice { notice = nil }
        sending += 1
        defer { sending -= 1 }
        let request = AgentTurn.Request(text: text, context: context, aim: aim ?? currentAim, skill: skill, styleKit: styleKit)
        // Retired at acceptance, never after the send's await returns: a hand-back that arrives meanwhile survives.
        let accept = { if let taken { self.retireNotSent(taken) } }
        let refusal: String?
        if steer { refusal = await session.steer(request, onAccepted: accept) }
        else {
            refusal = await session.send(request, startsNewTurn: startsNewTurn) {
                accept()
                onAccepted()
                syncProject()
            }
        }
        // Refused at admission: the same path as a refusal Core reports later, so the request is never lost.
        if let refusal {
            showRefusal(request, reason: refusal, key: taken?.key)
            return false
        }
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

    /// A handed-back entry as one send took it: its key and the generation it had then (#112).
    struct NotSentEntry: Equatable {
        let key: String
        let generation: Int
    }

    /// One request the chat handed back, keyed so a retry replaces it, in the order the chat accepted it (#112). Its
    /// generation grows each time a new hand-back replaces it, so a send retires only the generation it took.
    private struct NotSent {
        let key: String
        let generation: Int
        var request: AgentTurn.Request
        var reason: String
        var sequence: UInt64
    }

    private var notSent: [NotSent] = []
    @ObservationIgnored private var notSentGenerations = 0
    /// What wasn't sent, in its own region beside the transient notice: the reasons, and a quote of each request the
    /// composer doesn't hold. Keep, Discard, edit results and errors never hide or clear it (#112).
    private(set) var notSentText: String?
    /// What each entry was last announced as, by key, so a replacement that says the same isn't announced again.
    @ObservationIgnored private var announcedNotSent: [String: String] = [:]
    /// The entry the composer took back. Editing the draft keeps it; only clearing the composer completely drops it.
    @ObservationIgnored private var taken: NotSentEntry?

    /// The hand-back owner (#112). Invariant: every request the session hands back (a refused request, a stopped steer, an
    /// unsent answer) has exactly one entry here, keyed by its request, in the order the chat accepted it. An entry leaves
    /// only when (a) a send that carries its key and generation is accepted, or (b) the creator presses Dismiss.
    ///
    /// A new hand-back under a key replaces that entry with a new generation. The earliest of a batch comes back whole
    /// (text, attachments, aim, skill or kit) only into a composer that holds nothing else; the rest are quoted, and two
    /// drafts are never mixed. Each entry is announced once for what it says.
    private func handBack(_ items: [AgentChatSession.RefusedRequest]) {
        guard !items.isEmpty else { return }
        for item in items {
            notSentGenerations += 1
            let entry = NotSent(key: item.key, generation: notSentGenerations, request: item.request, reason: item.reason,
                                sequence: item.sequence)
            if let index = notSent.firstIndex(where: { $0.key == item.key }) { notSent[index] = entry } else { notSent.append(entry) }
            // The composer still holding this request now holds its newest generation.
            if taken?.key == item.key { taken = NotSentEntry(key: item.key, generation: entry.generation) }
        }
        notSent.sort { ($0.sequence, $0.key) < ($1.sequence, $1.key) }
        if taken == nil, let earliest = items.min(by: { $0.sequence < $1.sequence }),
           let entry = notSent.first(where: { $0.key == earliest.key }) {
            restore(entry)
        }
        showNotSent()
    }

    /// Puts an entry back into a composer that holds nothing else, whole, and marks it taken.
    private func restore(_ entry: NotSent) {
        guard composerTakes(entry.request) else { return }
        let request = entry.request
        let generated = request.skill.map { "/\($0.name)" } ?? request.styleKit.map { "Apply @\($0.mentionName)." }
        draft = request.text == generated ? "" : request.text
        draftSelection = nil
        attachments = request.context
        selectionAttachments = []
        aim = request.aim
        chosenSkill = request.skill
        chosenStyleKit = request.styleKit
        taken = NotSentEntry(key: entry.key, generation: entry.generation)
    }

    /// The send that took `entry` was accepted: that generation leaves the notice. A newer generation that arrived
    /// meanwhile stays, with its composer text. When the composer is then empty, the earliest remaining entry comes back
    /// whole, so each can leave through its own send. `forgetAnnouncement` is false only for an answer retried from its
    /// card, so the same refusal isn't announced again.
    private func retireNotSent(_ entry: NotSentEntry, forgetAnnouncement: Bool = true) {
        guard let index = notSent.firstIndex(where: { $0.key == entry.key && $0.generation == entry.generation }) else { return }
        notSent.remove(at: index)
        if forgetAnnouncement { announcedNotSent[entry.key] = nil }
        if taken == entry {
            // Sent another way (its question's card) while the composer still held it: the composer lets it go.
            draft = ""
            draftSelection = nil
            attachments = []
            aim = nil
            chosenSkill = nil
            chosenStyleKit = nil
            taken = nil
        }
        if taken == nil, let earliest = notSent.first { restore(earliest) }
        showNotSent()
    }

    /// Clearing the composer completely lets go of the entry it took; editing it doesn't. The aim chip alone isn't a
    /// draft: a send leaves it, as it leaves the request's own aim.
    private func releaseTakenIfCleared() {
        guard taken != nil, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, attachments.isEmpty,
              chosenSkill == nil, chosenStyleKit == nil else { return }
        taken = nil
    }

    /// Whether the region showing what wasn't sent is up, with its Dismiss.
    var showsNotSent: Bool { notSentText != nil }

    /// The creator dismissed what wasn't sent: every entry leaves, and the composer keeps whatever it holds as a draft.
    func dismissNotSent() {
        notSent.removeAll()
        announcedNotSent.removeAll()
        taken = nil
        showNotSent()
    }

    private func showNotSent() {
        guard !notSent.isEmpty else {
            notSentText = nil
            return
        }
        let holding = taken?.key
        var reasons: [String] = []
        for item in notSent where !reasons.contains(item.reason) { reasons.append(item.reason) }
        let quoted = notSent.filter { $0.key != holding }.map { "“\($0.request.text)”" }
        let joined = reasons.joined(separator: " ")
        let text: String
        switch quoted.count {
        case 0: text = joined
        case 1: text = "\(joined) Your request: \(quoted[0])"
        default: text = "\(joined) Your requests: \(quoted.joined(separator: " · "))"
        }
        notSentText = text
        // Announced per entry, never by comparing the region's text: a new entry, or one that now says something else.
        let fresh = notSent.filter { announcedNotSent[$0.key] != $0.reason + "\n" + $0.request.text }
        guard !fresh.isEmpty else { return }
        for item in fresh { announcedNotSent[item.key] = item.reason + "\n" + item.request.text }
        editor.announce(text)
    }

    /// A request refused before the chat accepted it: it joins the notice in the order it was refused, or replaces `key`.
    private func showRefusal(_ request: AgentTurn.Request, reason: String, key: String? = nil) {
        let sequence = session?.nextSequence() ?? UInt64(notSent.count + 1)
        handBack([.init(request: request, reason: reason, key: key ?? "refused-\(sequence)", sequence: sequence)])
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
        let context = attachments
        // Sending the request the composer took back: accepted, it leaves the notice; refused, it replaces its own entry.
        let handBack = taken
        draft = ""
        draftSelection = nil
        chosenSkill = nil
        chosenStyleKit = nil
        attachments = []
        selectionAttachments = []
        await send(message, steer: steer && skill == nil && kit == nil, context: context, skill: skill, preserveWhitespace: preserveWhitespace,
                   styleKit: kit, handBack: handBack)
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
        editor.app.unregisterChat(self, project: learningProject)
        closed = true
        endEffectAdjustment()
        session?.close()
        session = nil
        activity = .idle()
    }

    func stop() { session?.stop() }

    /// Requests the composer's Stop cancels: running turns and those still checking their connector.
    var stopAllCount: Int { max(activity.stoppableRequestCount, workingRows.count) + openQuestions.count }

    var composerStopLabel: String {
        let count = stopAllCount
        return count > 1 ? "Stop all (\(count))" : "Stop"
    }

    var composerStopHelp: String {
        let count = stopAllCount
        return count > 1
            ? "Stop all \(count) running requests at the next safe point"
            : "Stop at the next safe point"
    }

    func stopFromComposer() {
        let count = stopAllCount
        let wasRunning = stopAvailable
        stop()
        if count > 1 {
            editor.announce("Stopping all \(count) requests.")
        } else if wasRunning {
            editor.announce("Stopping request.")
        }
    }

    func stop(turnID: String) { session?.stop(turnID: turnID) }

    /// Stops a turn paused on its question: it ends, keeps its transcript and frees its slot for the next request.
    func stopQuestion(turnID: String, scopeLabel: String) {
        guard !closed, let session, session.openQuestions.contains(where: { $0.turnID == turnID }) else { return }
        session.stop(turnID: turnID)
        editor.announce("Stopped \(scopeLabel).")
    }

    /// A queued row's ×: the request leaves the queue and its saved row goes (#112).
    @discardableResult
    func removeQueued(id: String) -> Bool {
        if let session {
            let removed = session.removeQueued(id: id)
            if removed && session.projectRevision != syncedSessionProjectRevision {
                syncedSessionProjectRevision = session.projectRevision
                update(session.project, name: "Remove queued request")
            }
            return removed
        }
        guard persistedQueuedTurns.contains(where: { $0.id == id }),
              let updated = try? AgentTurns.removeQueued(editor.project, turnId: id, pinned: pinnedTurnIDs) else { return false }
        update(updated, name: "Remove queued request")
        return true
    }

    /// Run on (#112): runs the saved queue on the agent its header named. It carries that agent's binding, so a change since
    /// is refused, said on the composer line, and the header shows the new agent.
    func resumeQueued(binding: String? = nil) {
        guard !closed, disabledReason == nil, needsResumeQueued, let session else { return }
        syncProject()
        if let refusal = session.resumeQueued(binding: binding) { notice = refusal }
        refreshActivity()
    }

    func answerQuestion(turnID: String, answer: String) async {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !text.isEmpty, let session else { return }
        let pausedScope = session.openQuestions.first(where: { $0.turnID == turnID })?.scope
        let answerAim: AgentAim = pausedScope?.clipID.map(AgentAim.clip) ?? currentAim
        let request = AgentTurn.Request(text: text, aim: answerAim)
        sending += 1
        defer { sending -= 1 }
        // An unsent answer is shown under its question (#112): this one replaces it, so it leaves the notice as it goes out
        // and comes back under the same key if it is refused, at once or when its check fails, never twice.
        let key = AgentChatSession.answerKey(turnID)
        let held = notSent.first { $0.key == key }.map { NotSentEntry(key: $0.key, generation: $0.generation) }
        // Retired as the answer is taken, keeping its announcement: the same refusal again isn't announced twice.
        let refusal = await session.answer(turnID: turnID, answer: request) {
            if let held { self.retireNotSent(held, forgetAnnouncement: false) }
        }
        if let refusal { showRefusal(request, reason: refusal, key: key) }
    }

    func waitUntilIdle() async {
        await session?.waitUntilIdle()
    }

    /// Allow or Not Now. Allow carries the binding the banner showed; when the agent changed since, it is refused, the hold
    /// ends and the reason shows on the composer line (#112).
    func respond(_ approval: AgentChatApproval, allow: Bool) async {
        guard let session else { return }
        if allow { sending += 1 }
        defer { if allow { sending -= 1 } }
        if let refusal = await session.respond(to: approval, allow: allow) { notice = refusal }
        refreshActivity()
    }

    func setMode(_ mode: AgentThread.Mode) {
        guard optionReason == nil, self.mode != mode else { return }
        chosenMode = mode
        var project = editor.project
        if project.agentThread != nil { project.agentThread?.mode = mode; update(project, name: "Change chat mode") }
    }

    /// Chooses the chat's agent. While busy the picker waits (#112); while idle the choice applies at the next idle → busy
    /// edge, and nothing already held is touched: Allow and Run on carry the agent they showed.
    func selectProvider(_ provider: ProviderChoice) {
        guard provider.id != self.provider?.id, providerReason(provider) == nil, Self.supports(provider) else { return }
        selectedProviderID = provider.id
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
                check: { project, clipID, names in
                    await MediaTimelineCheck.run(project: project, clipID: clipID, names: names, shared: shared, projectURL: projectURL)
                }, agentWorkers: editor.makeIt.agentWorkers)
            session.readReviewLevel = { [weak self] in self?.editor.app.agentReviewLevel ?? .balanced }
            session.readContext = { [weak self] in self?.liveContext ?? .init() }
            self.syncedSessionProjectRevision = session.projectRevision
            session.learnings = editor.app.learnings.store
            session.markedFrame = { [weak self] aim in await self?.markedImage(aim) }
            session.onMarkCut = { [weak self] in self?.notice = Self.markCutNotice }
            session.onPicturesCapped = { [weak self] in self?.notice = Self.picturesCappedNotice }
            session.saveProposal = { [weak self, weak session] project in
                guard let self, let session, self.session === session else { return nil }
                self.syncedSessionProjectRevision = session.projectRevision
                return self.update(project, name: "Chat proposal")
            }
            session.onChange = { [weak self, weak session] in
                guard let self, let session, self.session === session else { return }
                let previousStatus = self.status
                let knownOffers = Set(self.turns.flatMap(\.offers).map(\.id))
                self.status = session.status
                self.refreshActivity()
                self.next = session.next
                self.handBack(session.takeRefusedRequests())
                let projectChanged = session.projectRevision != self.syncedSessionProjectRevision
                if projectChanged {
                    self.syncedSessionProjectRevision = session.projectRevision
                    self.update(session.project, name: "Chat proposal")
                }
                // A turn that finishes while another clip's turn still runs saves the project: its learning shows then.
                if case .running = session.status, !projectChanged {} else { self.refreshLearnings() }
                if let turn = self.turns.last {
                    self.announceProgress(turn, from: previousStatus)
                    for offer in turn.offers where offer.state == .offered && !knownOffers.contains(offer.id) {
                        let presentation = AgentOffers.presentation(offer, capLeft: self.capLeft)
                        self.editor.announce("\(turn.displayAgent) offered \(presentation.title.replacingOccurrences(of: " · ", with: ", ")).")
                    }
                }
            }
            self.session = session
            refreshActivity()
        } catch { notice = error.localizedDescription }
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
        default: break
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

    func redo(_ id: String, change changeID: String) {
        change("Redo chat change") { try AgentTurns.redo($0, turnId: id, changeId: changeID, pinned: pinnedTurnIDs) }
    }

    func redoReason(_ id: String, change changeID: String) -> String? {
        if isRunning { return Self.runningEditReason }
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
        if runningTurnBlocks(id, change: change) { return "Stop the running turn to undo a change." }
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
        } catch { notice = reason(for: error) }
    }

    func handEditUndoReason(_ id: String, at index: Int, event: AgentTurn.Event) -> String? {
        if isRunning { return "Stop the running turn to undo a change." }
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
    func applyUndo(_ plan: AgentTurns.UndoPlan) {
        // Every confirm checks the conflict again, whatever the shown plan said, and reopens with the new values.
        if let refreshed = try? AgentTurns.planUndo(editor.project, turnId: plan.turnId, changeId: plan.changeId),
           refreshed != plan {
            undoConfirmation = refreshed
            return
        }
        undoConfirmation = nil
        let turn = turns.first { $0.id == plan.turnId }
        let label = turn?.changes.first { $0.id == plan.changeId }?.label ?? "the turn"
        let only = plan.changeId.map { ProposalCursor(turnID: plan.turnId, changeID: $0) }
        if change("Undo chat change", resolvesProposal: plan.changeId == nil, only: only, { try AgentTurns.undo($0, plan: plan, confirmed: true, pinned: pinnedTurnIDs) }) {
            editor.announce("You undid \(label).")
        }
    }

    /// `only`: the one change this edit touches, which may change while other clips' turns run.
    @discardableResult private func change(_ name: String, resolvesProposal: Bool = false, only: ProposalCursor? = nil,
                                           _ apply: (Project) throws -> Project) -> Bool {
        let blocked = only.map { runningTurnBlocks($0.turnID, change: $0.changeID) } ?? isRunning
        guard !blocked, editor.capabilities.edit else { return false }
        do {
            let project = try apply(editor.project)
            if resolvesProposal { editor.resetAgentPreviewMode() }
            notice = nil
            guard project != editor.project else { return false }
            update(project, name: name)
            return true
        }
        catch { notice = reason(for: error); return false }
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
        if isRunning { return "Wait for the turn to finish before exporting." }
        if editor.exporting { return "An export is already running." }
        guard let target = proposalExportTarget else { return "The export needs one clip." }
        if let blocker = editor.exportBlockers([target], aspects: Self.proposalExportAspects).first { return blocker.reason }
        guard editor.canExportTargets([target]), editor.mediaExportable else { return editor.exportUnavailable ?? "This clip can't be exported yet." }
        return nil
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
        if isRunning { return Self.runningEditReason }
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
        guard !isRunning, editor.capabilities.edit, let redo = effectEditRedo else { return false }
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
        default: break
        }
    }

    func refreshOfferPrerequisites() async {
        guard !TestProcess.isRunning, !closed,
              turns.contains(where: { $0.offers.contains(where: { $0.kind == .generateMusic && $0.state == .offered }) }) else { return }
        hasMusicKey = await editor.app.providerKeyStore.hasKey(for: "elevenlabs")
    }

    func offerReason(_ offer: AgentTurn.Offer, ignoringCap: Bool = false) -> String? {
        if offer.state != .offered { return offer.state.rawValue.capitalized }
        if !editor.capabilities.edit { return "This project can't be edited." }
        if isRunning { return "Stop the running turn to open this offer." }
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
        session.reserveChatPurchase = { [weak self] amount in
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

    func musicQuoteReason(_ candidate: MusicCandidate) -> String? {
        guard let offer = matchingMusicOffer, candidate.source == .generated else { return nil }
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
        editor.videoSpendBudget.reservePurchase(amount, extra: allowedTopUps[offerID] ?? 0)
    }

    func recordMusicPurchase(_ offer: AgentTurn.Offer, assetID: String?, title: String, price: Decimal, usedExtra: Decimal) {
        if musicOffer?.id == offer.id { musicOffer = nil }
        recordPurchase(offerID: offer.id, assetID: assetID, title: title, usd: price, usedExtra: usedExtra)
    }

    func recordPurchase(offerID: String, assetID: String?, title: String, usd: Decimal, usedExtra: Decimal = 0, continuing: Bool = false) {
        guard var thread = editor.project.agentThread,
              let index = thread.turns.firstIndex(where: { $0.offers.contains(where: { $0.id == offerID }) }),
              let offerIndex = thread.turns[index].offers.firstIndex(where: { $0.id == offerID && ($0.state == .offered || continuing && $0.state == .bought) }) else { return }
        if !continuing || assetID != nil { thread.turns[index].offers[offerIndex].state = .bought }
        if let assetID { thread.turns[index].offers[offerIndex].assetId = assetID }
        thread.turns[index].events.append(.init(kind: .bought, undoName: "$" + NSDecimalNumber(decimal: usd).stringValue, target: title, at: Date()))
        let extra = allowedTopUps[offerID] ?? 0
        allowedTopUps[offerID] = continuing && extra > usedExtra ? extra - usedExtra : nil
        var project = editor.project
        project.agentThread = thread
        update(project, name: "Record chat purchase")
    }

    /// A paid learning request, recorded when it is sent as a purchase on the turn that offered the rule, else on the latest
    /// history row, never on a queued request (#112), so a reopened editor still counts it against this video's cap.
    /// Why a priced action can't run: the chat has nowhere durable for its receipt (#112). Nil when it has.
    var receiptRoomReason: String? { AgentTurns.hasReceiptRoom(editor.project) ? nil : AgentChatSession.chatFullReason }

    func recordLearningCharge(turnID: String, skill: String, usd: Decimal) {
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$" + NSDecimalNumber(decimal: usd).stringValue,
                                      target: "Learning for \(skill)", at: Date())
        update(AgentTurns.recordCharge(receipt, sourceTurnId: turnID, in: editor.project, mode: mode), name: "Record chat purchase")
    }

    private func attachPurchase(offerID: String, assetID: String) {
        var project = editor.project
        guard var thread = project.agentThread,
              let turn = thread.turns.firstIndex(where: { $0.offers.contains(where: { $0.id == offerID }) }),
              let offer = thread.turns[turn].offers.firstIndex(where: { $0.id == offerID && ($0.state == .offered || $0.state == .bought) }) else { return }
        thread.turns[turn].offers[offer].state = .bought
        thread.turns[turn].offers[offer].assetId = assetID
        project.agentThread = thread
        update(project, name: "Attach chat purchase")
    }
}

private extension AgentChatSession.Status {
    var isApprovalRequired: Bool { if case .approvalRequired = self { true } else { false } }
}
