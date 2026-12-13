import AppKit
import Foundation
import Observation
import VoxClipCore
import VoxClipMedia

@MainActor @Observable final class AgentChatViewModel {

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

    /// A request the chat didn't send, keyed by the session that accepted it and its acceptance number (#114 C5).
    private struct Unsent: Equatable {
        let session: Int
        let order: Int
        let text: String
    }
    /// What wasn't sent, one entry per request in the order it was accepted. An entry is never matched by its words, so two
    /// requests that say the same thing are both quoted. The quote stays until the creator dismisses it (#114 A4, C3, C5).
    private var unsent: [Unsent] = []
    /// Numbers each session the chat makes, so a new session's acceptance numbers never meet an older one's (#114 C5).
    private var sessionSerial = 0
    /// The quote of what wasn't sent: “Not sent: “…””, quoting each request in order (#114 X1).
    var quote: String? { unsent.isEmpty ? nil : AgentChatSession.notSentNotice(unsent.map(\.text)) }

    /// The one passing line beside the quote: an error, a refusal, a fallback or a notice about a request that went out. A
    /// new line replaces it; a successful decision or a new send removes it, and the quote stays (#114 C3, XT1, XT2, H1).
    private func postNotice(_ text: String) {
        line = text
        lineGeneration = nil
    }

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

    /// Quotes what a session didn't send, each request once under its own key, and says so (#114 X1, C5).
    private func quoteUnsent(_ items: [AgentChatSession.UnsentRequest], session serial: Int) {
        for item in items where !unsent.contains(where: { $0.session == serial && $0.order == item.order }) {
            unsent.append(.init(session: serial, order: item.order, text: item.request.text))
        }
        unsent.sort { ($0.session, $0.order) < ($1.session, $1.order) }
        editor.announce(AgentChatSession.notSentNotice(items.map(\.request.text)))
    }

    /// Clears the quote of what wasn't sent (#114 C3).
    func dismissQuote() { unsent.removeAll() }
    var aim: AgentAim? { didSet { noteAim() } }
    var currentAim: AgentAim { aim ?? .clip(editor.renderedActiveClipID) }
    let frameMarks = FrameMarkComposer()

    var markSendNote: String? {
        guard currentAim.kind == .mark, let provider, let shared = editor.app.shared,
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
    private(set) var chosenStyleKit: StyleKit?
    private(set) var attachments: [AgentTurn.Context] = []
    @ObservationIgnored private var selectionAttachments: [AgentTurn.Context] = []
    private(set) var focusRevision = 0
    private(set) var modeMenuRevision = 0
    @ObservationIgnored private var consumedModeMenuRevision = 0
    private(set) var selectedProviderID: String?
    private var sending = 0
    private var closed = false
    private var allowedTopUps: [String: Decimal] = [:]
    private var musicOffer: AgentTurn.Offer?
    private(set) var hasMusicKey: Bool?
    @ObservationIgnored private var session: AgentChatSession?
    #if DEBUG
    /// Test seam: the attached session, so a test can stand in for one of its callbacks (#114 NM3).
    var sessionForTesting: AgentChatSession? { session }
    #endif
    @ObservationIgnored private var sessionKey: String?

    init(editor: EditorModel) {
        self.editor = editor
        learningProject = editor.project.id
        editor.app.registerChat(self, project: learningProject)
    }

    @ObservationIgnored private let learningProject: String

    /// Whether this thread approved the connector's API key; Approve for a learning needs it, as Save as skill does.
    func learningKeyApproved(_ connector: ConnectorID) -> Bool { session?.hasKeyApproval(for: connector) == true }

    func learning(for turn: AgentTurn) -> Learning? {
        guard turn.kind == .agent, let learning = editor.app.learnings.learning(project: editor.project.id, turn: turn.id) else { return nil }
        if learning.state == .declined && !editor.app.learnings.declinedHere.contains(learning.id) { return nil }
        return learning
    }

    func reviewLearning(_ learning: Learning) {
        editor.app.learnings.review(learning.id)
        showSkillSettings()
    }

    var turns: [AgentTurn] { _ = editor.projectRevision; return editor.project.agentThread?.turns ?? [] }
    var mode: AgentThread.Mode { editor.project.agentThread?.mode ?? chosenMode }
    var isRunning: Bool { if case .running = status { true } else { sending > 0 && !status.isApprovalRequired } }
    var stopAvailable: Bool { isRunning }
    /// A turn can still publish: it is running or being checked before it starts. Every decision on the project (Keep,
    /// Undo, choosing a version, Redo, effects, offers, settings, export) waits for it. A question ends its turn, so it
    /// blocks nothing (#114 round 8).
    var turnCanPublish: Bool { isRunning }

    /// Why a decision waits for a running or checked turn (#114): “Stop the running turn to …”. Nil when no turn can publish.
    func publishReason(to action: String) -> String? {
        turnCanPublish ? "Stop the running turn to \(action)." : nil
    }

    /// The aim of the request the session is checking or working on, queued or resumed, so the card's “Revising…” follows
    /// the request actually going out, not the last saved turn (#114 Z11, R8).
    private(set) var workingAim: AgentAim?
    /// The question cards of this chat, by turn instance. Each sits under its turn; a session built for another connector or
    /// model takes them over, so an answer still carries its question (#114 round 9).
    private(set) var questions: [AgentChatSession.TurnKey: AgentChatSession.Question] = [:]
    /// The question cards already said aloud (#114 W4).
    @ObservationIgnored private var announcedQuestions: Set<AgentChatSession.TurnKey> = []
    /// The turn the session still runs; a restored snapshot keeps only it running (#114 round 7).
    var liveTurnID: String? { session?.liveTurnID }

    /// The question a turn ended with in this chat, if any: the card under that turn shows it. The project decides: only a
    /// copy of the turn that ended with the question has a card (#114 W5).
    func question(for turn: AgentTurn) -> AgentChatSession.Question? {
        guard let question = questions[.init(turn)], AgentChatSession.ended(turn, with: question) else { return nil }
        return question
    }

    /// The one rule for answering a question card (#114 round 9). It answers only while its turn is the thread's latest,
    /// nothing runs or is checked, no request waits (such as an answer behind a key approval) and the chat can send. The
    /// transcript, the review inbox and its count all read this, so a second answer can't go out.
    func questionReason(for turn: AgentTurn) -> String? {
        guard let last = turns.last, AgentChatSession.TurnKey(last) == AgentChatSession.TurnKey(turn) else {
            return "A later request came after this question."
        }
        if let disabledReason { return disabledReason }
        if turnCanPublish { return "Claude is working on a later request." }
        if session?.hasWaitingRequests == true { return "A message is waiting to go out." }
        return nil
    }

    /// The question waiting for the creator: the latest turn's, while its card can answer (#114 V7).
    var reviewQuestion: AgentChatSession.Question? {
        guard let last = turns.last, let question = question(for: last), questionReason(for: last) == nil else { return nil }
        return question
    }

    func elapsedTime(at time: Date = Date()) -> TimeInterval {
        activity.startedAt.map { max(0, (activity.endedAt ?? time).timeIntervalSince($0)) } ?? 0
    }

    var currentStepLabel: String? {
        guard let step = activity.activeStep else { return nil }
        let label = stepLabels[step.labelKey] ?? "Working"
        let clips = editor.project.edits.clips
        let target = clips.firstIndex { $0.id == step.targetClipID }.map { index in
            clips[index].title.flatMap { $0.isEmpty ? nil : $0 } ?? "Clip \(index + 1)"
        } ?? "the edit"
        return label.replacingOccurrences(of: "{target}", with: target)
    }

    var foldedActivitySummary: String? {
        let steps = activity.finishedSteps
        guard !steps.isEmpty else { return nil }
        return Self.stepSummary(steps.count, seconds: Int(elapsedTime()))
    }

    func workerLabel(_ worker: AgentChatActivity.Worker) -> String { "Clip \(worker.clipNumber)" }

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
        guard let connector = ConnectorID(rawValue: turn.connector) else { return "The connector that ran this turn is unavailable." }
        switch connector {
        case .claudeCode, .codex:
            if case .approvalRequired(let approval) = status, approval.connector == connector { return AgentSkillDraft.keyApprovalReason }
            guard let signIn = editor.app.cliSignIn(connector) else { return "Select this agent to check how it’s signed in." }
            if signIn == .apiKey && session?.hasKeyApproval(for: connector) != true { return AgentSkillDraft.keyApprovalReason }
        case .ollama, .lmstudio, .appleFoundation: break
        default:
            if session?.hasKeyApproval(for: connector) != true { return AgentSkillDraft.keyApprovalReason }
        }
        return skillDraftReason
    }

    var skillDraftPriceReason: String? {
        if let prepared = skillDraftQuote, session?.hasKeyApproval(for: prepared.connectorID) != true {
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
                let prepared = try await AgentSkillDraft.prepare(turn, shared: shared, connector: editor.app.connector(turn.connector))
                try Task.checkCancellation()
                if prepared.maximumUSD != nil {
                    guard session?.hasKeyApproval(for: prepared.connectorID) == true else {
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

    private func openSkillDraft(_ prepared: AgentSkillDraft.Prepared, approved: Bool, dispatch: AgentSkillDraft.Dispatch? = nil) async throws {
        let markdown = try await prepared.send(approved: approved, keyApproved: session?.hasKeyApproval(for: prepared.connectorID) == true,
                                               dispatch: dispatch)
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
        if let reason = publishReason(to: "change this setting") { return reason }
        if status.isApprovalRequired { return "Answer the key approval first." }
        return nil
    }

    func providerReason(_ provider: ProviderChoice) -> String? {
        optionReason ?? localChatReason(provider) ?? editor.app.detectedConnectorStatus[provider.id].flatMap { connectorReason($0, provider: provider) }
    }

    func billing(_ provider: ProviderChoice) -> String {
        let connector = ConnectorID(rawValue: provider.id)
        if let connector, editor.app.cliSignIn(connector) == .apiKey { return "billed to your key" }
        switch connector {
        case .claudeCode: return "on your plan"
        case .codex: return "on your ChatGPT plan"
        case .anthropic, .openai: return "billed to your key"
        case .ollama, .lmstudio: return "on this Mac"
        default: return ""
        }
    }

    func refreshProviders(all: Bool = false) async {
        guard !TestProcess.isRunning, !closed else { return }
        let app = editor.app
        for provider in all ? providers : [provider].compactMap({ $0 }) {
            if Task.isCancelled || closed { return }
            let result = await app.connectorStatus(provider)
            guard !closed else { return }
            applyConnectorStatus(result, for: provider)
        }
    }

    /// A fresh connector check: the selected connector found ready clears an unavailable status, which can make the latest
    /// question answerable, so the observer looks again (#114 A2).
    func applyConnectorStatus(_ result: ConnectorStatus?, for provider: ProviderChoice) {
        if result == .ready, provider.id == self.provider?.id, case .unavailable = status { status = .idle }
        announceAnswerableQuestion()
    }

    var disabledReason: String? {
        if editor.projectSwitchLocked { return "Wait for the project switch to finish." }
        if status.isApprovalRequired { return "Approve this key for the thread to send." }
        guard editor.capabilities.writable else {
            return "This project opened read-only, so the chat can't change it. Save a copy to edit."
        }
        guard provider != nil else {
            return "Choose an AI in Settings › AI to chat. Start from a recording, the panels and Export work without one."
        }
        if let connectorDisabledReason { return connectorDisabledReason }
        if let transcription { return "The chat starts when \(transcription.label) is transcribed · \(transcription.percent)%." }
        if !editor.capabilities.edit { return "Locate the recording to chat. Your edits are all here." }
        return nil
    }

    var connectorDisabledReason: String? {
        guard let provider else { return nil }
        guard Self.supports(provider) else {
            return "Choose a chat connector in Settings › AI. Find Clips still uses \(editor.app.harnessModelName(provider))."
        }
        if let reason = localChatReason(provider) { return reason }
        if let id = ConnectorID(rawValue: provider.id), AgentChatSession.needsModel(id, model: editor.app.effectiveModel(for: provider)) {
            // A local server with no model selected can't chat, whatever its probe says; Send stays off and the draft stays.
            return connectorReason(.noModels, provider: provider)
        }
        if let status = editor.app.detectedConnectorStatus[provider.id], let reason = connectorReason(status, provider: provider) { return reason }
        if case .unavailable(let status) = self.status { return connectorReason(status, provider: provider) }
        return nil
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

    nonisolated static func purchaseAmount(_ event: AgentTurn.Event) -> Decimal? {
        guard event.kind == .bought, let separator = event.undoName.lastIndex(of: "$") else { return nil }
        return Decimal(string: String(event.undoName[event.undoName.index(after: separator)...]), locale: Locale(identifier: "en_US_POSIX"))
    }

    func setUp(_ connector: ConnectorID) {
        // A running or checked session is never detached: its turn could no longer publish or be stopped (#114 XM3).
        guard setUpReason == nil, editor.app.selectOnboardingConnector(connector.rawValue) else { return }
        selectedProviderID = connector.rawValue
        detachSession()
        status = .idle
        openVoxClipSettings(pane: "ai")
    }

    /// Why setting up or switching the AI waits: a turn that can still publish keeps its session (#114 XM3).
    var setUpReason: String? { publishReason(to: "switch the AI") }

    func switchToClaudeCode() {
        guard setUpReason == nil, let claude = providers.first(where: { $0.id == ConnectorID.claudeCode.rawValue }) else { return }
        if providerReason(claude) == nil { selectProvider(claude) }
        else { setUp(.claudeCode) }
    }

    func syncProject() {
        noteAim()
        validateWordAim()
        validateMarkAim()
        session?.updateProject(editor.project)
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
        endEffectAdjustment()
        effectEditRedo = nil
        retargetedEffectKeys.removeAll()
    }

    func clearEffectEditRedo() {
        effectEditRedo = nil
    }

    func send(_ text: String, steer: Bool = false, context: [AgentTurn.Context] = [], aim: AgentAim? = nil, skill: ResolvedSkill? = nil,
              preserveWhitespace: Bool = false, styleKit: StyleKit? = nil, startsNewTurn: Bool = false, onAccepted: () -> Void = {}) async {
        let text = preserveWhitespace ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !text.isEmpty, disabledReason == nil, let session = currentSession() else { return }
        session.reviewLevel = editor.app.agentReviewLevel
        // A send starts from a fresh passing line; the aim check below can post its own, which stays (#114 D3).
        clearNotice()
        syncProject()
        if !isRunning { session.context = .init(clipID: editor.renderedActiveClipID, playhead: editor.playhead, capLeft: capLeft) }
        let request = AgentTurn.Request(text: text, context: context, aim: aim ?? currentAim, skill: skill, styleKit: styleKit)
        sending += 1
        if steer { await session.steer(request) }
        else {
            await session.send(request, startsNewTurn: startsNewTurn) {
                onAccepted()
                syncProject()
            }
        }
        sending -= 1
        announceAnswerableQuestion()
    }

    /// A question card's answer is an ordinary request: the option's text with the composer's aim and attached context, while
    /// the draft stays. It goes out only while the latest turn's card can answer (#114 R2, V4).
    func answer(_ text: String) async {
        guard let last = turns.last, question(for: last) != nil, questionReason(for: last) == nil else { return }
        let context = attachments
        attachments = []
        selectionAttachments = []
        await send(text, context: context)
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
        draft = ""
        draftSelection = nil
        chosenSkill = nil
        chosenStyleKit = nil
        attachments = []
        selectionAttachments = []
        await send(message, steer: steer && skill == nil && kit == nil, context: context, skill: skill, preserveWhitespace: preserveWhitespace, styleKit: kit)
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
        session?.stop()
        session = nil
        activity = .idle()
    }

    func stop() { session?.stop() }

    /// What a session is built for: the provider, its model, CLI path and server address.
    private var connectorKey: String? {
        guard let provider else { return nil }
        return [provider.id, editor.app.effectiveModel(for: provider), editor.app.string("llm.cliPath.\(provider.id)"),
                editor.app.string("llm.baseUrl.\(provider.id)")].joined(separator: "\n")
    }

    func respond(_ approval: AgentChatApproval, allow: Bool) async {
        guard let session else { return }
        if allow { sending += 1 }
        await session.respond(to: approval, allow: allow)
        if allow { sending -= 1 }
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
            if project.agentThread == nil { sessionKey = nil }
            return changed
        }
    }

    func selectProvider(_ provider: ProviderChoice) {
        guard provider.id != self.provider?.id, providerReason(provider) == nil, Self.supports(provider) else { return }
        selectedProviderID = provider.id
        detachSession()
        status = .idle
        announceAnswerableQuestion()
    }

    /// The old connector's session is detached so it can't publish later, as on Windows (#114 X12). The question stays:
    /// the next session takes it over (#114 round 8).
    private func detachSession() {
        session?.onChange = nil
        session?.saveProposal = nil
        session?.onUnsent = nil
        session = nil
        sessionKey = nil
        workingAim = nil
    }

    private func currentSession() -> AgentChatSession? {
        if isRunning || status.isApprovalRequired { return session }
        guard let shared = editor.app.shared, let provider, localChatReason(provider) == nil, let key = connectorKey else { return nil }
        let model = editor.app.effectiveModel(for: provider)
        if sessionKey == key { return session }
        detachSession()
        do {
            let connector = editor.app.connector(provider.id)
            let estimate: ClosedRange<Decimal>? = model == "claude-sonnet-5-5" ? (Decimal(2) / 100)...(Decimal(6) / 100) : nil
            let projectURL = editor.document.fileURL
            let session = try AgentChatSession(project: editor.project, shared: shared, connector: connector,
                model: model, effort: provider.decisionEffort ?? .high, defaultMode: mode,
                estimatedUSD: estimate, projectURL: projectURL,
                check: { project, clipID, names in
                    await MediaTimelineCheck.run(project: project, clipID: clipID, names: names, shared: shared, projectURL: projectURL)
                }, agentWorkers: editor.makeIt.agentWorkers)
            session.adopt(questions)
            session.learnings = editor.app.learnings.store
            session.markedFrame = { [weak self] aim in await self?.markedImage(aim) }
            session.onMarkCut = { [weak self] fallback in self?.postNotice(Self.markCutRequestNotice(fallback)) }
            session.onPicturesCapped = { [weak self] pictures, positions in
                self?.postNotice(Self.picturesCappedNotice(pictures: pictures, positions: positions))
            }
            session.onPictureUnavailable = { [weak self] mark in self?.pictureUnavailable(mark) }
            sessionSerial += 1
            let serial = sessionSerial
            session.onUnsent = { [weak self] items in self?.quoteUnsent(items, session: serial) }
            session.saveProposal = { [weak self, weak session] project in
                guard let self, let session, self.session === session else { return nil }
                return self.update(project, name: "Chat proposal")
            }
            session.onChange = { [weak self, weak session] in
                guard let self, let session, self.session === session else { return }
                let previousStatus = self.status
                let knownOffers = Set(self.turns.flatMap(\.offers).map(\.id))
                self.status = session.status
                self.workingAim = session.workingAim
                self.questions = session.questions
                self.refreshActivity()
                self.next = session.next
                self.update(session.project, name: "Chat proposal")
                if case .running = session.status {} else { self.refreshLearnings() }
                defer { self.announceAnswerableQuestion() }
                if let turn = self.turns.last {
                    self.announceProgress(turn, from: previousStatus)
                    for offer in turn.offers where offer.state == .offered && !knownOffers.contains(offer.id) {
                        let presentation = AgentOffers.presentation(offer, capLeft: self.capLeft)
                        self.editor.announce("\(turn.displayAgent) offered \(presentation.title.replacingOccurrences(of: " · ", with: ", ")).")
                    }
                }
            }
            self.session = session
            announcedActivityStep = nil
            stepAnnouncement = nil
            refreshActivity()
            sessionKey = key
            return session
        } catch { postNotice(error.localizedDescription); return nil }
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

    /// The one observer of the answerable question. It runs after everything that can change whether the latest card
    /// answers: a send or approval settling, a project sync, a session update, a connector check and a provider choice. It
    /// says the question once, the first time its card can answer; one a later request superseded at once is never said, and
    /// a session taking the cards over says nothing new (#114 V8, W4, A2).
    private func announceAnswerableQuestion() {
        guard let last = turns.last, let question = reviewQuestion, announcedQuestions.insert(.init(last)).inserted else { return }
        editor.announce("\(last.displayAgent) asks: \(question.text)")
    }

    func keep(_ id: String) {
        if change("Keep turn", resolvesProposal: true, { try AgentTurns.keep($0, turnId: id) }) {
            editor.announce("You kept 1 turn.")
        }
    }
    func keepAll() {
        let count = pendingCount
        if change("Keep all turns", resolvesProposal: true, { try AgentTurns.keepAll($0) }) {
            editor.announce("You kept \(count) \(count == 1 ? "turn" : "turns").")
        }
    }

    func keepSafeReviewRows() {
        let count = safeReviewRows.count
        if change("Keep safe changes", { try AgentTurns.keepSafe($0) }) { editor.announce("You kept \(count) changes.") }
    }

    func keepReviewRow(_ row: ReviewRow) {
        if change("Keep chat change", { try AgentTurns.keepChange($0, turnId: row.turnID, changeId: row.change.id) }) {
            editor.announce("You kept \(row.change.label).")
        }
    }

    func keepAlternateRow(_ row: ReviewRow, alternateID: String) {
        if change("Keep version \(alternateID)", { try AgentTurns.chooseAlternate($0, turnId: row.turnID, changeId: row.change.id, alternateId: alternateID) }) {
            editor.announce("You kept version \(alternateID) of \(row.change.label).")
        }
    }

    func redo(_ id: String, change changeID: String) {
        change("Redo chat change") { try AgentTurns.redo($0, turnId: id, changeId: changeID) }
    }

    func redoReason(_ id: String, change changeID: String) -> String? {
        if let reason = publishReason(to: "change this proposal") { return reason }
        guard editor.capabilities.edit else { return "This project can't be edited." }
        do { _ = try AgentTurns.redo(editor.project, turnId: id, changeId: changeID); return nil }
        catch AgentTurns.Refusal.conflict { return "You changed this since undoing it. Redo would replace your change." }
        catch AgentTurns.Refusal.unavailable(let reason) { return reason }
        catch { return "This change can't be redone from the chat." }
    }

    func undoReason(_ id: String, change: String? = nil) -> String? {
        if let reason = publishReason(to: "undo a change") { return reason }
        if let reason = reviewEditReason { return reason }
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
        guard reviewEditReason == nil else { return }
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
        if change("Undo \(event.undoName)", { try AgentTurns.undoHandEdit($0, turnId: id, at: index, event: event) }) {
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
        if change("Undo chat change", resolvesProposal: plan.changeId == nil, { try AgentTurns.undo($0, plan: plan, confirmed: true) }) {
            editor.announce("You undid \(label).")
        }
    }

    /// Every proposal edit, Keep, Undo and choosing a version included, waits while a turn can still publish (#114).
    @discardableResult private func change(_ name: String, resolvesProposal: Bool = false,
                                           _ apply: (Project) throws -> Project) -> Bool {
        guard !turnCanPublish, editor.capabilities.edit else { return false }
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

    private func reason(for error: Error) -> String {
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
        change("Keep \(card.title)") { try AgentTurns.keepEffect(card, in: $0) }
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
        if change(name, { try AgentTurns.undoEffects(cards, in: $0) }) {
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
        // Matched by the offer's stable ID, also after its version was withdrawn (#114 S8).
        guard let project = AgentOffers.recordPurchase(editor.project, offerID: offerID, assetID: assetID, title: title, usd: usd,
                                                       at: Date(), continuing: continuing) else { return }
        let extra = allowedTopUps[offerID] ?? 0
        allowedTopUps[offerID] = continuing && extra > usedExtra ? extra - usedExtra : nil
        update(project, name: "Record chat purchase")
    }

    /// A paid learning request, recorded when it is sent as a purchase on the turn that offered the rule (or the last turn),
    /// so a reopened editor still counts it against this video's cap.
    func recordLearningCharge(turnID: String, skill: String, usd: Decimal) {
        guard var thread = editor.project.agentThread,
              let index = thread.turns.lastIndex(where: { $0.id == turnID }) ?? thread.turns.indices.last else { return }
        thread.turns[index].events.append(.init(kind: .bought, undoName: "$" + NSDecimalNumber(decimal: usd).stringValue,
                                                target: "Learning for \(skill)", at: Date()))
        var project = editor.project
        project.agentThread = thread
        update(project, name: "Record chat purchase")
    }

    private func attachPurchase(offerID: String, assetID: String) {
        guard let project = AgentOffers.attachPurchase(editor.project, offerID: offerID, assetID: assetID) else { return }
        update(project, name: "Attach chat purchase")
    }
}

private extension AgentChatSession.Status {
    var isApprovalRequired: Bool { if case .approvalRequired = self { true } else { false } }
}
