import Foundation
import Synchronization

/// One process-wide recency counter for billing (#112): every completed sign-in probe the app records and every chat check
/// takes the next number, so the app can tell which of the two is newer for a connector and CLI path.
public enum BillingRecency {
    private static let counter = Mutex<UInt64>(0)
    public static func next() -> UInt64 { counter.withLock { $0 &+= 1; return $0 } }
}

@MainActor public final class AgentChatSession {
    public struct Question: Sendable, Equatable {
        public let text: String
        public let answers: [String]
    }

    /// A turn instance: its ID and when it was made, in whole milliseconds as a save writes it. A snapshot restore or a
    /// saved and reloaded copy keeps it; an ordinal ID reused after Undo doesn't match it (#114 V3).
    public struct TurnKey: Hashable, Sendable {
        public let id: String
        public let createdAtMS: Int64
        public init(_ turn: AgentTurn) {
            id = turn.id
            // The writer's exact rounding, so a saved and reverted copy of the turn has the same key (#114 W1).
            createdAtMS = UTCTimestamp.milliseconds(from: turn.createdAt) ?? Int64((turn.createdAt.timeIntervalSince1970 * 1000).rounded())
        }
    }

    /// A question a turn ended with. The turn is finished: the answer is the next request, built from the project as it is
    /// then and sent to the agent selected then (#114 round 8).
    public struct AskedQuestion: Sendable, Equatable {
        public let turn: TurnKey
        public let question: Question
    }

    /// A refusal returned before the chat accepted the request (#112).
    public struct Refusal: Equatable, Sendable {
        public let reason: String
    }

    public enum Status: Sendable, Equatable {
        case idle, running(String, step: Int), finished, stopped, budget(Int), question(Question)
        case unavailable(ConnectorStatus), failed(String), modelUnavailable(String), approvalRequired(AgentChatApproval)
    }

    public struct Context: Sendable {
        public var clipID: String?
        public var playhead: Double?
        public var selection: [AgentTurn.Context]
        public var capLeft: Decimal?

        public init(clipID: String? = nil, playhead: Double? = nil, selection: [AgentTurn.Context] = [], capLeft: Decimal? = nil) {
            self.clipID = clipID; self.playhead = playhead; self.selection = selection; self.capLeft = capLeft
        }
    }

    public private(set) var project: Project
    public private(set) var projectRevision: UInt64 = 0
    public private(set) var status: Status = .idle
    public var isRunning: Bool { !activeRuns.isEmpty || preflightingCount > 0 }
    /// Requests `stop()` cancels: running turns and those still in preflight.
    public var stoppableRequestCount: Int { Set(activeRuns.keys).union(preflightingIDs).count }

    public var runningTurns: [AgentChatActivity.RunningTurn] {
        scheduler.running.compactMap { entry in
            guard let live = activeRuns[entry.id] else { return nil }
            return AgentChatActivity.RunningTurn(
                id: live.run.turn.id,
                requestID: live.run.requestID,
                scope: live.committed.scope,
                requestText: live.run.turn.request.text,
                progress: live.progress,
                step: live.step,
                startedAt: live.startedAt,
                activeStep: live.activeStep,
                finishedSteps: live.finishedSteps,
                thoughtSummary: live.thoughtSummary,
                stopping: live.stopping,
                scenePhase: Self.scenePhase(live)
            )
        }
    }

    public var queuedRequests: [AgentChatActivity.QueuedTurn] {
        scheduler.queuedItems().compactMap { item in
            if let pending = pendingRequests[item.entry.id] {
                return AgentChatActivity.QueuedTurn(
                    id: item.entry.id,
                    request: pending.request,
                    scope: item.entry.scope,
                    placement: item.placement
                )
            }
            if let resuming = resumingRuns[item.entry.id] {
                return AgentChatActivity.QueuedTurn(
                    id: item.entry.id,
                    request: resuming.run.turn.request,
                    scope: item.entry.scope,
                    placement: item.placement
                )
            }
            return nil
        }
    }

    /// The questions still open (#114, #112), derived from the project: a turn this session recorded a question for ended
    /// with it, and no later turn other than a queued one overlaps its scope (its clip, or the full take). Another clip's
    /// later turn leaves it open; a full-take turn closes every one. Queued and held rows never close one.
    public var openQuestions: [AgentChatActivity.OpenQuestion] { openQuestions(ignoring: nil) }

    /// The card under a turn this session recorded a question for, open or not, while the project's copy of the turn is
    /// the one that ended with it (#114 W5). A closed card stays in the transcript, disabled.
    public func askedCard(for turn: AgentTurn) -> AgentChatActivity.OpenQuestion? {
        let key = TurnKey(turn)
        guard let question = questions[key], Self.ended(turn, with: question) else { return nil }
        return .init(turn: key, scope: questionScope(of: turn), question: question)
    }

    /// `openQuestions`, leaving out one turn: an answer's own row, so it never closes the question it answers.
    private func openQuestions(ignoring ignoredTurnID: String?) -> [AgentChatActivity.OpenQuestion] {
        guard !questions.isEmpty, let turns = project.agentThread?.turns else { return [] }
        var open: [AgentChatActivity.OpenQuestion] = []
        for (index, turn) in turns.enumerated() {
            let key = TurnKey(turn)
            guard let question = questions[key], Self.ended(turn, with: question) else { continue }
            let scope = questionScope(of: turn)
            // A later row closes it only once its request went out: one stopped or failed before its connector changes
            // nothing (r18 V4, the same rule as history). An answer that went out keeps it closed while its row survives,
            // whichever clip a steer moved it to (r20 Z4).
            let closed = turns[(index + 1)...].contains { later in
                later.state != .queued && later.id != ignoredTurnID && !neverSent(later)
                    && (questionScope(of: later).overlaps(scope) || answeredQuestions[TurnKey(later)] == key)
            }
            if !closed { open.append(.init(turn: key, scope: scope, question: question)) }
        }
        return open
    }

    private func questionScope(of turn: AgentTurn) -> AgentChatScope {
        AgentChatScope.resolve(request: turn.request, in: project, defaultClipID: openClipID)
    }

    /// Whether the project's copy of a turn is the one that ended with `question`: finished (it has a completion time and
    /// isn't running), with the question in its saved summary. Any review state counts, so a turn with one row undone keeps
    /// its question. A restored snapshot from before the question, such as a stopped running copy, has no completion time
    /// (#114 W5, A1). The cards only supply the answer options for a turn this confirms.
    public nonisolated static func ended(_ turn: AgentTurn, with question: Question) -> Bool {
        guard turn.completedAt != nil, turn.state != .running else { return false }
        let asked = question.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return turn.summary.contains(String(String.UnicodeScalarView(asked.unicodeScalars.prefix(600))))
    }

    /// Whether a request that hasn't gone out yet overlaps `scope` (#112, #114): one checking its agent, promoted and not
    /// yet started, queued, or held for approval or behind Run on. The full take overlaps every clip.
    public func hasWaitingRequests(in scope: AgentChatScope) -> Bool {
        let waiting = scheduler.running.filter { activeRuns[$0.id] == nil } + scheduler.queued
        return waiting.contains { $0.scope.overlaps(scope) } || approvalStoppedRuns.contains { $0.run.scope.overlaps(scope) }
    }

    /// Whether a request admitted and running overlaps `scope` (r17 R5). A question on that scope waits for it as for a waiting
    /// request: an Undo can restore a snapshot without the running answer's row, and the card must not answer twice.
    public func hasRunningRequests(in scope: AgentChatScope) -> Bool {
        runningScope(overlapping: scope) != nil
    }

    /// The scope of a request admitted and running that overlaps `scope`: `scope` itself first, then the full take, then
    /// another clip (r18 RULEHOLES5). A question card it blocks names it. A run a delivered steer moved works on the scope
    /// its committed aim says (r20 Z1); the scheduler keeps the slot it was admitted to.
    public func runningScope(overlapping scope: AgentChatScope) -> AgentChatScope? {
        let running = scheduler.running.compactMap { activeRuns[$0.id]?.committed.scope }.filter { $0.overlaps(scope) }
        return running.first { $0 == scope } ?? running.first { $0 == .wholeProject } ?? running.first
    }

    /// The aims of the requests being checked or worked on (#114 R8, #112): each running turn's as its steers retarget it,
    /// and each request still checking its agent.
    public var workingAims: [AgentAim] {
        scheduler.running.compactMap { entry in
            if let live = activeRuns[entry.id] { return live.run.turn.request.aim }
            guard preflightingIDs.contains(entry.id) else { return nil }
            return pendingRequests[entry.id]?.request.aim ?? resumingRuns[entry.id]?.run.turn.request.aim
        }
    }

    /// The scope an admitted run answering `key`'s question works on, or nil when no run answers it (r21 A3). Session state,
    /// not rows: while that run is active its card stays closed and a typed message never answers the question again, even
    /// after a steer moved the run to another clip and an Undo restored a snapshot without its row. After the run ends, the
    /// row link (r20 Z4) and the Undo and Redo rules decide.
    public func answeringScope(for key: TurnKey) -> AgentChatScope? {
        activeRuns.values.first { $0.run.answers == key }?.committed.scope
    }

    /// Whether an answer to `key`'s question waits to go out: queued, checking or held (#112). A held one keeps its card
    /// closed until Run on sends it or its row is removed.
    public func isAnswerWaiting(for key: TurnKey) -> Bool {
        pendingRequests.contains { id, pending in
            pending.answers?.turn == key && (scheduler.queued.contains { $0.id == id } || preflightingIDs.contains(id))
        }
    }

    /// The saved rows of the requests not admitted yet (#112, r17 R3): promoted or checking (still saved as queued until
    /// admission), queued or held, in the order they were accepted, so a check promoted past a blocked request keeps its
    /// saved place (r18 S8). A restored snapshot's queued rows are replaced by these, so Undo never brings back a request
    /// that ran or was removed, and never drops one that still waits.
    public var queuedTurnIDs: [String] {
        // Only saved requests not admitted yet are ordered: an admitted run never takes a waiting row's place (r19 W4).
        let waiting = (scheduler.running + scheduler.queued).filter { pendingRequests[$0.id]?.turnID != nil }
        return scheduler.inAcceptanceOrder(waiting).compactMap { pendingRequests[$0.id]?.turnID }
    }

    /// The answer as it goes out: it carries the question it answers (#114 round 8).
    nonisolated static func answerMessage(question: String, answer: String) -> String {
        "You asked: “\(question)” My answer: \(answer)"
    }

    /// The header of the quote of requests that weren't sent: “Not sent: “…””, quoting each in order (#114 X1).
    public nonisolated static func notSentNotice(_ texts: [String]) -> String {
        "Not sent: " + texts.map { "“\($0)”" }.joined(separator: ", ")
    }

    public var activity: AgentChatActivity { activity(withWorkers: agentWorkers.snapshot) }
    public func activity(withWorkers workers: [AgentChatActivity.Worker]) -> AgentChatActivity {
        var visible = workers
        for entry in scheduler.running {
            guard let live = activeRuns[entry.id], live.activeHarness != nil,
                  let step = live.activeStep, let target = step.targetClipID,
                  let index = project.edits.clips.firstIndex(where: { $0.id == target }),
                  !visible.contains(where: { $0.clipNumber == index + 1 }) else { continue }
            let state: AgentChatActivity.Worker.State = step.kind == .proposeTimeline ? .applying : .checking
            visible.append(.init(id: "harness-\(live.run.turn.id)-\(step.ordinal)", clipNumber: index + 1, state: state,
                                 startedAt: step.startedAt, endedAt: nil))
        }
        let running = runningTurns
        let queued = queuedRequests
        let questions = openQuestions
        var answering: [TurnKey: AgentChatScope] = [:]
        for live in activeRuns.values { if let key = live.run.answers { answering[key] = live.committed.scope } }
        if let primary = primaryLiveRun {
            return .init(state: status, turnID: primary.run.turn.id, startedAt: primary.startedAt, endedAt: nil,
                         activeStep: primary.activeStep, finishedSteps: primary.finishedSteps, workers: visible,
                         thoughtSummary: primary.thoughtSummary, runningTurns: running, queuedTurns: queued, openQuestions: questions,
                         stoppableRequestCount: stoppableRequestCount, approvalBanner: approvalBanner, neededApproval: neededApproval,
                         answeringScopes: answering)
        }
        return .init(state: status, turnID: lastActivityTurnID, startedAt: lastActivityStartedAt, endedAt: lastActivityEndedAt,
                     activeStep: nil, finishedSteps: lastFinishedSteps, workers: visible, thoughtSummary: "",
                     runningTurns: running, queuedTurns: queued, openQuestions: questions,
                     stoppableRequestCount: stoppableRequestCount, approvalBanner: approvalBanner, neededApproval: neededApproval,
                     answeringScopes: answering)
    }

    private let agentWorkers: AgentChatWorkers
    private var lastActivityTurnID: String?
    private var lastActivityStartedAt: Date?
    private var lastActivityEndedAt: Date?
    private var lastFinishedSteps: [AgentChatActivity.FinishedStep] = []

    struct RequestMetrics {
        let loop: String
        let elapsedMS: Int
        let replies: Int
        let inputTokens: Int?
        let outputTokens: Int?
        let cacheReadTokens: Int?
        let cacheWriteTokens: Int?
        let inputIncludesCache: Bool
        var totalTokens: Int? {
            guard let inputTokens, let outputTokens else { return nil }
            if inputIncludesCache { return inputTokens + outputTokens }
            guard let cacheReadTokens, let cacheWriteTokens else { return nil }
            return inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens
        }
    }
    private(set) var lastRequestMetrics: RequestMetrics?
    public private(set) var next: [String] = []
    private var storedContext: Context
    /// The editor's live context (open clip, playhead, cap left), read at each admission and step, never cached from the last
    /// send (#112). Without a reader the session uses the context it was given.
    public var readContext: (@MainActor () -> Context)?
    public var context: Context {
        get { readContext?() ?? storedContext }
        set { storedContext = newValue }
    }
    public var onChange: (() -> Void)?
    public var beginStatusProbe: ((AgentChatBinding) -> ((ConnectorStatus) -> Void)?)?
    public var saveProposal: ((Project) -> Project?)?
    /// Whether the editor holds a run's running row, asked at the connector gate right before each send (r24 D8, r25 E1).
    /// The chat puts the row into the editor then; false means the editor couldn't take it, so the run stops there and a
    /// request that never went out waits behind Run on with its row instead of going out unrecorded.
    public var admitsRunningRow: ((String) -> Bool)?
    /// The editor's acceptance of a resume's running row, before the session publishes it (ACCEPTANCE2). Nil keeps the
    /// Core path: the stamped row is saved directly. A nil result, or a result whose row is not running, leaves the saved
    /// row stopped and the resume held.
    public var acceptResume: ((Project) -> Project?)?
    /// Why the chat can't write its project now, or nil (r25 E1): the app's one predicate. Nothing starts and nothing goes out
    /// while it gives a reason.
    public var writeReason: (() -> String?)?
    /// The creator's learnings (#113). When set, each request carries the skills and recent decisions, and a valid
    /// `learn` offer on a finished turn is added here. Nil sends neither and drops every offer.
    public var learnings: LearningsStore?

    let shared: SharedResources
    /// The connector of the pinned binding, or of the latest busy period while idle.
    private(set) var connector: any LLMConnector
    public var markedFrame: (@MainActor (AgentAim) async -> LLMImage?)?
    #if DEBUG
    /// Test seam: awaited with the rest of a request's preparation, before its marks are checked (#114 K2). It can throw,
    /// as a tool host that can't start does, to fail a request before it reaches the connector (r18 V1).
    var preparingRequest: (@MainActor () async throws -> Void)?
    /// Test seam: awaited just before a Claude Code or Codex session's tool host starts listening. It can throw, as a
    /// listener that can't start does (r19 U5).
    var startingToolHost: (@MainActor () async throws -> Void)?
    #endif
    /// Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile, with the
    /// aim it went out with instead: the mark's clip, or the full take. It is about that message, never the composer's aim
    /// (#114 H1).
    public var onMarkCut: (@MainActor (AgentAim) -> Void)?
    /// Called when a request goes out with more marks than it carries pictures for, with how many pictures went and how many
    /// marks went as their positions only, counted after the final check (#114 H1, I1). Never for a connector that takes no
    /// images.
    public var onPicturesCapped: (@MainActor (_ pictures: Int, _ positions: Int) -> Void)?
    /// Called when a mark's picture couldn't be taken for a request that goes out, with that mark: Claude gets its position
    /// (#114 I4).
    public var onPictureUnavailable: (@MainActor (AgentAim) -> Void)?
    /// The most marked pictures one request carries (ADR-R48).
    public static let maxMarkPictures = 3
    private var model: String
    private var effort: Effort
    private let stepBudget: Int
    /// The scene switch as it was when the session was made (scene plan package 5): the scene and music tools are listed
    /// and answer only while it is on.
    let scenes: Bool
    private var defaultMode: AgentThread.Mode
    private var estimatedUSD: ClosedRange<Decimal>?
    /// Spending approval, kept per thread and binding (#112): allowing one connector never allows another.
    private var keyApprovedBindings: Set<String> = []
    /// The app's provider, read only at the idle → busy edge (#112).
    private let provider: @MainActor () -> AgentChatProvision
    /// The binding pinned for the current busy period; nil while idle (#112). While busy the app shows it.
    public private(set) var binding: AgentChatBinding?
    /// The binding of the latest busy period, nil until the first one: what the last check's status was about.
    public private(set) var lastBinding: AgentChatBinding?
    /// What the latest check found a binding's billing to be (#112): its connector, key and CLI path, the sign-in it found
    /// (nil when it couldn't tell) and its label, and its number on `BillingRecency`, so the app can weigh it against its own
    /// probe of that connector and CLI path and a priced prepare's finding. Billing isn't part of the key.
    public struct CheckedBilling: Equatable, Sendable {
        public let connector: ConnectorID
        public let key: String
        public let signIn: CLISignIn?
        public let label: String
        public let sequence: UInt64
        public let cliPath: String
    }
    /// The newest check of each connector and CLI path (#112): a check of one agent never replaces or hides another's.
    private var checkedBillings: [String: CheckedBilling] = [:]

    /// What the newest check of `connector` at `cliPath` found, or nil before one classified it (#112).
    public func checkedBilling(connector: ConnectorID, cliPath: String) -> CheckedBilling? {
        checkedBillings[connector.rawValue + ":" + cliPath]
    }

    /// When a priced prepare last found a binding, by key, billed to a key this thread hasn't allowed (#112).
    private var neededApprovals: [String: UInt64] = [:]

    /// A priced prepare found `binding` billed to a key that this thread hasn't allowed (#112). The app's lookup offers Allow
    /// for that exact binding until a newer probe or check says otherwise.
    public func noteNeedsApproval(_ binding: AgentChatBinding) { neededApprovals[binding.key] = BillingRecency.next() }

    /// When a priced prepare last found the binding with `key` needs approval, or nil.
    public func needsApprovalRecency(_ key: String) -> UInt64? { neededApprovals[key] }

    /// Spending approval (#112), its one owner: whether this thread allowed metered billing for this binding. The chat's
    /// checks pass the pinned binding; the app passes the binding it shows for a learning or a skill draft.
    public func isApproved(_ binding: AgentChatBinding) -> Bool { keyApprovedBindings.contains(approvalKey(binding.key)) }

    /// Allow for this thread, for one exact binding (#112): a priced action's own inline Allow. When the banner holds the
    /// thread for this same binding, the one release (`releaseApproval`) runs first, and its refusal, when the agent changed,
    /// comes back for the row to show. Either way the action's own binding is then approved, so its price can follow. An
    /// Allow for any other binding only approves that binding: it never releases held work.
    @discardableResult
    public func allow(_ binding: AgentChatBinding) -> String? {
        var refusal: String?
        if let held = approvalNeeded, held.bindingKey == binding.key {
            refusal = releaseApproval(held).refusal
        }
        keyApprovedBindings.insert(approvalKey(binding.key))
        refreshStatusAndNotify()
        return refusal
    }

    /// The busy period's own binding is what its requests run on.
    private var keyApproved: Bool { binding.map(isApproved) ?? false }

    /// The pinned connector while busy (#112), for a request the app sends on the busy period's agent.
    public var pinnedConnector: (any LLMConnector)? { isBusy && binding != nil ? connector : nil }

    private func approvalKey(_ bindingKey: String) -> String { threadID + "\n" + bindingKey }
    let projectURL: URL?
    let decodeFrames: (@Sendable (URL, [Double]) async throws -> [HarnessResult.Frame])?
    /// Draws `read_frames`' finished picture through the export's route; the Mac app supplies it.
    let finishedFrames: HarnessFinishedDraw?
    /// Where pages are checked and stored (scene plan package 5): the app's `SceneToolHost`; nil where none can be made.
    let sceneHost: HarnessSceneHost?
    let music: HarnessMusicLibrary?
    let check: (@Sendable (Project, String, [String]) async throws -> JSONValue)?
    private let delay: @Sendable (Duration) async throws -> Void
    let now: @Sendable () -> Date
    private let prompt: AgentChatPrompt
    /// The prompt with the scene and music tools (version 15), made only while the scene switch is on.
    private let scenePrompt: AgentChatPrompt?
    /// Whether this busy period's runs list the scene and music tools: the switch is on, the connection keeps the
    /// conversation (Claude Code, Codex; never a local server, step 6) and doesn't bill by the token
    /// (`AgentScenes.onTokenBilledConnectors`). Set by each connector check that finds out.
    private(set) var sceneTools = false

    var scheduler: AgentChatScheduler
    private var nextRequestOrdinal = 0
    private var nextTurnOrdinal = 0
    /// How new turn IDs are made (r25 E7). The app's are unique across a document's versions; tests keep sequential ones.
    public var turnIDs: AgentTurnIDs = .standard
    /// A waiting request's earlier row IDs, from before a reload saved it again under a fresh one (r25 E7): a later reload to
    /// a version with one of those rows finds the same request, matched by its text, as legacy IDs repeat.
    private var turnAliases: [String: Set<String>] = [:]
    /// A request waiting to go out (#112): the request and its saved queued row. Session only: the question it answers,
    /// bound when it was accepted (#114 XM4), and for a steer turned into a request, its aimed row as it was when the steer
    /// was accepted (#114 V3). A reload reopens a saved row as an ordinary request.
    private struct PendingRequest {
        var request: AgentTurn.Request
        var turnID: String?
        var answers: AskedQuestion? = nil
        var steer: Steer? = nil
        /// What was open when the creator sent it, whatever its aim schedules against: the clock a range in its reply is on
        /// (review 2c, 3c). Not known for a row reopened from the saved queue or a steer turned into a request.
        var clock: RequestClock = .unknown
    }

    /// The clock the times in a request's reply are on (review 2c, 3c): the clip open when the creator sent it, Full Take, or
    /// not known (a request reopened from the saved queue, a steer turned into a request). Not known is never guessed: a range
    /// on it places nothing until the creator uses the playhead.
    enum RequestClock: Equatable, Sendable { case clip(String), fullTake, unknown }

    /// An accepted steer, with its aimed row as it was then (#114 V3). The steered revision is checked against it: a row
    /// kept, chosen or undone meanwhile makes the revision stale. Its acceptance number is the request's.
    struct Steer {
        var request: AgentTurn.Request
        var row: AgentChange?
    }

    private var pendingRequests: [String: PendingRequest] = [:]
    /// The acceptance number each saved queued row was given in this session (r21 A1), kept after the request leaves the
    /// queue, so a Revert that brings the row back returns it to its place instead of numbering it again.
    private var rowAcceptance: [String: UInt64] = [:]
    /// The questions turns ended with in this session, by turn instance. The answer options live only here; each card stays
    /// with its turn while it is open (#114 round 9, #112).
    public private(set) var questions: [TurnKey: Question] = [:]
    private var awaitingResume = false { didSet { syncPromotionHold() } }
    public var needsResume: Bool { awaitingResume && scheduler.queued.contains(where: { !$0.isResume }) }
    private var activeRuns: [String: LiveRun] = [:]
    private var resumingRuns: [String: LiveRun] = [:]
    /// Every Continue a write hold or a stopped check kept, in the order they were held (WRITABILITY3). One slot used to
    /// drop the other when two resumes paused together.
    private var resumableRuns: [LiveRun] = []
    /// Moves on when the creator sends a new request to an idle chat: what stopped before it is left behind. Run on, Allow,
    /// Continue and Try Again go on with the same work.
    private var workPeriod: UInt64 = 0
    /// Turns a check stopped at a step boundary because the thread needed spending approval, in the order they stopped.
    /// Allow resumes them before the queue runs (#112).
    private var approvalStoppedRuns: [LiveRun] = []
    private var preflightingIDs: Set<String> = []
    private var preflightStoppingIDs: Set<String> = []
    /// Checks the composer's Stop caught (#112). Stop holds the queue and never loses input, so a request it caught before
    /// it started goes back to the held queue; a caller's own cancellation isn't Stop and drops its request as before. The
    /// stop epoch can't tell these apart: both cancel the check's task, and Run on may have re-stamped the entry since.
    private var stopHeldIDs: Set<String> = []
    /// A caller's own cancellation during the check (EE5). It wins over Stop: the request is quoted, never held behind Run on.
    private var callerCancelledIDs: Set<String> = []
    /// Moved on by the composer's Stop (Stop all) and by close(), and by nothing else (#112). Every chat work unit carries
    /// the epoch of the creator action that authorized it (`entryEpochs` while it is queued, promoted, checking or resuming;
    /// `LiveRun.epoch` once it runs), and the one gate, `passesGate`, lets it go on only while that epoch is current.
    private var stopEpoch: UInt64 = 0
    private var entryEpochs: [String: UInt64] = [:]
    private var preflightTasks: [String: Task<Void, Never>] = [:]
    private var preflightingCount: Int { preflightingIDs.count }
    /// The thread's spending approval (#112): a check found metered billing on this unapproved thread. While it is set
    /// nothing new starts: queued requests stay ordinary saved rows and run in order after Allow.
    private var approvalNeeded: AgentChatApproval? { didSet { syncPromotionHold() } }

    /// Whether any work waits for the thread's approval: a queued request or a turn its check stopped.
    private var hasApprovalWaiters: Bool {
        !scheduler.queued.isEmpty || !approvalStoppedRuns.isEmpty
    }

    /// The approval the thread needs while work waits for it (#112).
    public var neededApproval: AgentChatApproval? {
        guard let approvalNeeded, !keyApprovedBindings.contains(approvalKey(approvalNeeded.bindingKey)), hasApprovalWaiters else { return nil }
        return approvalNeeded
    }

    /// The one inline approval banner, derived from state: the thread needs approval while work waits for it. Not Now ends
    /// the hold, so the banner goes with it (#112).
    public var approvalBanner: AgentChatApproval? { neededApproval }
    private var lastTerminalStatus: Status = .idle
    private final class EntryWaiter {
        let requestID: String
        let scope: AgentChatScope
        var cancelled = false
        let continuation: CheckedContinuation<Void, Never>
        init(requestID: String, scope: AgentChatScope, continuation: CheckedContinuation<Void, Never>) {
            self.requestID = requestID
            self.scope = scope
            self.continuation = continuation
        }
    }
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// The turns whose request crossed its connector gate in this session (r17 R1, r18 V1). With `unsentTurnIDs` they decide
    /// which turns' text outbound history may carry; a turn in neither, from before this session, falls back to its saved
    /// shape. Session-only: the schema stays at v10.
    private(set) var reachedConnectorTurnIDs: Set<String> = []
    /// The question each answer whose request crossed its gate answered (r20 Z4), by the answer row's turn instance. While
    /// that row survives, its question stays closed, wherever a delivered steer moved the row; an Undo that removes the row
    /// opens it again. Session-only, like the questions themselves.
    private var answeredQuestions: [TurnKey: TurnKey] = [:]
    /// The turns this session admitted whose request hasn't crossed its connector gate (r18 V1): inserted at admission,
    /// removed at the gate. Whatever their state (running, checking, stopped, failed before the connector), their text never
    /// went out, so no other request's history carries it.
    private(set) var unsentTurnIDs: Set<String> = []
    /// The aim each running row is saved with (r19 W1). It has exactly two writers: admission writes the request's own aim
    /// (a resume, the aim its row already has), and the connector gate writes the aim of what went out. Every save of the
    /// row reads it through `savedAim(of:)`, so a step-start, tool-call, question, Stop or error save never writes the
    /// run's working aim. A run's entry goes when the run does.
    private var savedAims: [String: SavedAim] = [:]
    private struct SavedAim { var aim: AgentAim? }
    private var entryWaiters: [EntryWaiter] = []
    /// A running turn waiting to move onto a steer's scope before it builds that step (#145).
    private final class ScopeWaiter {
        var requestID: String { target.id }
        let target: AgentChatScheduler.Entry
        private var continuation: CheckedContinuation<Bool, Never>?
        init(target: AgentChatScheduler.Entry, continuation: CheckedContinuation<Bool, Never>) {
            self.target = target
            self.continuation = continuation
        }
        func resume(_ claimed: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(returning: claimed)
        }
    }
    private var scopeWaiters: [ScopeWaiter] = []

    struct CheckInput: Equatable {
        private let project: Project
        let clipID: String
        let targets: [String]

        init(project: Project, clipID: String, targets: [String], turnID: String) {
            var snapshot = project
            snapshot.agentThread?.turns.removeAll { $0.id == turnID }
            self.project = snapshot
            self.clipID = clipID
            self.targets = targets
        }
    }

    struct Run {
        var requestID: String = ""
        var scope: AgentChatScope = .wholeProject
        var turn: AgentTurn
        var range: AgentAimBounds.Range? = nil
        var checkedInput: CheckInput? = nil
        var results: [JSONValue] = []
        /// The pictures read_frames drew since the last request went out: they go with the next request and its retries,
        /// beside any marked message's own, and never again.
        var images: [LLMImage] = []
        /// The places in `results` of the looks whose pictures wait in `images`.
        var waitingLooks: [Int] = []
        /// The pictures handed a look handle without a row so far: their ids count on from here, never from the saved
        /// steps, which a Continue reloads capped (review 2 of the finished picture, point 9).
        var pictureHandles = 0
        /// The steers that went out in this run, rendered into each request after their marks are checked again.
        var steering: [AgentTurn.Request] = []
        var feedback: String? = nil
        var refusal: String? = nil
        var refusedTool: String? = nil
        var didMatchRetry = false
        var claims: [String] = []
        /// The marks whose pictures already went out in this run; a steer with a new mark sends its own (ADR-R48).
        var sentMarks: [AgentAim] = []
        /// The marks on the messages going out with the next request, in order: the turn's own, then each steer's.
        var outgoingMarks: [AgentAim] = []
        /// The question this turn's request answers: it goes out with the answer (#114 round 8).
        var question: String?
        /// The card whose question `question` is (r20 Z4).
        var answers: TurnKey?
        /// What was open when the creator sent the request (`PendingRequest.clock`): times in a reply are on its clock.
        var clock: RequestClock = .unknown
        /// The message's own aim when it was a mark: the mark, or its clip once its frame is cut. It goes out with the message
        /// whatever aim a steer moves the run to, so "this" still has its place (#114 J3).
        var ownAim: AgentAim?
        /// The aimed change as it was when the turn (or its latest steer) took aim. A revision of a row kept, chosen or
        /// undone since then is stale (#114 T4).
        var aimedChange: AgentChange?
        /// The proposals this run may look at, by the id it was given (`LookHandle`).
        var looks: [String: LookHandle] = [:]
        /// How often this run looked at each clip's finished picture: `AgentChatSession.looksPerClip` at most.
        var finishedLooks: [String: Int] = [:]
        /// Scene plan package 5, step 4: the run asked for the guide, so it directs a clip, within `AgentScenes`' limits.
        var directing = false
        /// The pages written or edited so far, passed or refused: after the first the run is correcting.
        var pageAttempts = 0
        /// Set when a directing run used its 45 minutes: every tool then answers "Finish now", and only this step is left.
        var lastStep: Int?
        /// The time the run may take, shared by its copies; a harness run's CLI process reads it while it waits.
        var sceneClock = AgentRunClock()

        /// An ordinary run again, without what directing gave it: the results so far, the pictures waiting to go, and the
        /// directing budget and clock (review 5, cause 7).
        mutating func leaveDirecting() {
            directing = false
            results = []
            images = []
            waitingLooks = []
            pageAttempts = 0
            lastStep = nil
            sceneClock = AgentRunClock()
        }
    }

    nonisolated static func aimedChange(_ aim: AgentAim?, in project: Project) -> AgentChange? {
        guard let aim, aim.kind == .change, let turnID = aim.turnId, let changeID = aim.changeId else { return nil }
        return project.agentThread?.turns.first { $0.id == turnID }?.changes.first { $0.id == changeID }
    }

    private final class LiveRun {
        var run: Run
        /// Steers accepted for this run that the next step hasn't taken yet, each with its aimed row (#112, #114 V3).
        var pendingSteering: [Steer] = []
        var stopping = false
        var progress = ""
        var step = 1
        var startedAt: Date
        var endedAt: Date?
        var activeStep: AgentChatActivity.Step?
        var finishedSteps: [AgentChatActivity.FinishedStep] = []
        var thoughtSummary = ""
        var thoughtAttempt: UUID?
        var activeHarness: HarnessHTTP?
        var harnessTask: Task<RawCompletion, Error>?
        var task: Task<Void, Never>?
        /// The steers taken for the next request that haven't reached the connector yet. A stop hands them back to the
        /// composer with the pending ones (#112); they count as sent only when that request goes out (#114 Y5).
        var undispatched: [Steer] = []
        /// Steers the cycle guard kept out of this turn, because moving it would leave two turns waiting on each other (#145).
        /// They are no part of any request the turn sends, so the gate never clears them: each becomes its own request when
        /// the turn ends, or is handed back.
        var deferred: [Steer] = []
        /// Steers taken for the request being built. They join `run.steering` only when that request crosses the connector
        /// gate, so a build that fails first leaves the run as it was (#145).
        var stagedSteering: [AgentTurn.Request] = []
        /// The notices about this run's request being prepared: a cut mark, a picture that couldn't be taken, pictures past
        /// the limit. They are told only when that request goes out, and dropped when it doesn't (#114 I4). Each run keeps
        /// its own, so one run's Stop drops only its notices.
        var provisional: [@MainActor () -> Void] = []
        /// The stop epoch the creator action that started this run was taken under (#112): the gate compares it.
        var epoch: UInt64 = 0
        /// A fresh request's own text until its first connector send (#112). A run stopped before that send ends stopped,
        /// and this comes back in the quote, so its input is never lost.
        var unsentRequest: AgentTurn.Request?
        /// The question and the aimed row a request carried when it was admitted, kept until the connector gate so a write
        /// hold can put the same request back (REGRESSIONS1).
        var unsentAnswers: AskedQuestion?
        var unsentSteer: Steer?
        /// The saved queued row the request was admitted from, if any (#112): its refusal names it, so a reload that brings
        /// that row back replaces the quoted copy.
        var unsentSourceTurnID: String?
        /// Stopped because the chat couldn't write its project (r25 E1): an unsent request waits again behind Run on, and a
        /// Continue keeps its checkpoint.
        var heldForWrite = false
        /// The work period this turn stopped in, and whether it failed: what `continueCovers` reads.
        var stoppedIn: UInt64 = 0
        var failed = false
        /// Started by Continue or an approval's resume.
        var resumed = false
        /// Something went out since this admission (r25 E1): only the first send of an admission asks whether the project can
        /// be written and holds the run's row. Later steps rely on the pause, which stops a run at once when the project can't
        /// be written, so a short hold such as a project switch never cuts a turn in half.
        var sentSinceAdmission = false

        /// The request parts that last went out, or that admission gave the run (r20 Z1, Z2): its aim, the aim's range and the
        /// aimed change. A step retargeted for steers that never crossed the gate gives them back when the run ends, so
        /// Continue, a hand-back, a converted steer and Try Again read what the row says.
        var committed: Committed

        init(run: Run, startedAt: Date) {
            self.run = run
            self.startedAt = startedAt
            committed = Committed(run)
        }
    }

    /// See `LiveRun.committed`.
    private struct Committed {
        var aim: AgentAim?
        var range: AgentAimBounds.Range?
        var aimedChange: AgentChange?
        /// The scope that aim works on: the admitted scope until the gate commits another aim.
        var scope: AgentChatScope

        init(_ run: Run, scope: AgentChatScope? = nil) {
            aim = run.turn.request.aim
            range = run.range
            aimedChange = run.aimedChange
            self.scope = scope ?? run.scope
        }

        func restore(_ run: inout Run) {
            run.turn.request.aim = aim
            run.range = range
            run.aimedChange = aimedChange
            run.scope = scope
        }
    }

    /// The gate couldn't commit a changed aim to the row: the chat can't hold it, so the request doesn't go out (r20 Z1).
    private struct ChatFullAtGate: Error {}

    /// One session per chat (#112): the app makes it when the chat attaches and never replaces it. `provider` is read only
    /// at each idle → busy edge, and its binding is pinned until the session is idle again.
    public init(project: Project, shared: SharedResources, provider: @escaping @MainActor () -> AgentChatProvision,
                stepBudget: Int = 8, context: Context = .init(), projectURL: URL? = nil,
                decodeFrames: (@Sendable (URL, [Double]) async throws -> [HarnessResult.Frame])? = nil,
                finishedFrames: HarnessFinishedDraw? = nil,
                sceneHost: HarnessSceneHost? = nil,
                music: HarnessMusicLibrary? = nil,
                check: (@Sendable (Project, String, [String]) async throws -> JSONValue)? = nil,
                now: @Sendable @escaping () -> Date = { Date() },
                delay: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                agentWorkers: AgentChatWorkers = .init()) throws {
        self.project = project; self.shared = shared; self.provider = provider
        self.finishedFrames = finishedFrames
        self.sceneHost = sceneHost
        // It starts unbound: only an idle → busy edge reads the provider (#112).
        connector = UnboundConnector(reason: ""); model = ""; effort = .high; defaultMode = .propose; estimatedUSD = nil
        self.agentWorkers = agentWorkers
        self.scheduler = AgentChatScheduler(maxConcurrent: AgentChatScheduler.defaultMaxConcurrent)
        self.stepBudget = max(1, stepBudget); self.storedContext = context
        scenes = AgentScenes.enabled
        self.projectURL = projectURL; self.decodeFrames = decodeFrames
        self.music = music; self.check = check; self.delay = delay; self.now = now
        prompt = try AgentChatPrompt(shared: shared)
        scenePrompt = scenes ? try AgentChatPrompt(shared: shared, scenes: true) : nil
        restorePersistedQueuedTurns()
    }

    /// A session whose every busy period runs on one connector: the provider always gives this binding.
    public convenience init(project: Project, shared: SharedResources, connector: any LLMConnector, model: String,
                            effort: Effort = .high, stepBudget: Int = 8, defaultMode: AgentThread.Mode = .propose,
                            estimatedUSD: ClosedRange<Decimal>? = nil,
                            context: Context = .init(), projectURL: URL? = nil,
                            decodeFrames: (@Sendable (URL, [Double]) async throws -> [HarnessResult.Frame])? = nil,
                            finishedFrames: HarnessFinishedDraw? = nil,
                            sceneHost: HarnessSceneHost? = nil,
                            music: HarnessMusicLibrary? = nil,
                            check: (@Sendable (Project, String, [String]) async throws -> JSONValue)? = nil,
                            now: @Sendable @escaping () -> Date = { Date() },
                            delay: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                            agentWorkers: AgentChatWorkers = .init()) throws {
        let fixed = AgentChatBinding(connectorID: connector.id, model: model, effort: effort, estimatedUSD: estimatedUSD,
                                     defaultMode: defaultMode)
        try self.init(project: project, shared: shared, provider: { .bound(fixed, connector) }, stepBudget: stepBudget,
                      context: context, projectURL: projectURL, decodeFrames: decodeFrames, finishedFrames: finishedFrames,
                      sceneHost: sceneHost, music: music, check: check,
                      now: now, delay: delay, agentWorkers: agentWorkers)
    }

    /// Busy (#112), the one derivation: work runs, checks its connector, was promoted and not yet launched, resumes, or
    /// waits unheld in the queue. A question ends its turn, so it keeps nothing busy (#114). Held work (waiting for approval
    /// or for Run on, a held resume included) isn't busy and pins nothing.
    public var isBusy: Bool {
        !scheduler.running.isEmpty || !activeRuns.isEmpty || !preflightingIDs.isEmpty
            || (!scheduler.queued.isEmpty && !scheduler.holdsPromotion)
    }

    /// Refused when the agent changed between what the banner or queue header showed and what it would run on.
    public static let agentChangedReason = "The agent changed. Check where these will run, then try again."

    /// The idle → busy edge (#112): reads the app's provider and pins its binding until the session is idle again. While
    /// busy the pinned binding stands, whatever the provider says. An action that showed a binding (Allow, Run on) carries
    /// its key and is refused on any mismatch. A stale Unavailable status clears here.
    private func admitBinding(expecting expected: String? = nil) -> String? {
        if isBusy {
            // A busy period always began at an edge that pinned its binding; the provider is never read while busy.
            guard let binding else {
                assertionFailure("A busy chat session has no pinned binding")
                return Self.agentChangedReason
            }
            if let expected, expected != binding.key { return Self.agentChangedReason }
            return nil
        }
        switch provider() {
        case .refused(let reason):
            return reason
        case .bound(let next, let nextConnector):
            if let expected, expected != next.key { return Self.agentChangedReason }
            // A local server with no model selected can't chat: the request comes back unaccepted and the status stays.
            if Self.needsModel(nextConnector.id, model: next.model) { return Self.needsModelReason }
            binding = next; lastBinding = next; connector = nextConnector
            model = next.model; effort = next.effort; defaultMode = next.defaultMode; estimatedUSD = next.estimatedUSD
            if case .unavailable = lastTerminalStatus { lastTerminalStatus = .idle }
            return nil
        }
    }

    /// Not Now, or an Allow for an agent that changed (#112): the hold ends. Turns their check stopped stay ordinary stopped
    /// rows, queued requests stay saved and wait for Run on, and the approval clears so the next check asks again.
    private func endApprovalHold() {
        let held = Set(approvalStoppedRuns.map { ObjectIdentifier($0) })
        resumableRuns.removeAll { held.contains(ObjectIdentifier($0)) }
        approvalStoppedRuns.removeAll()
        if scheduler.queued.contains(where: { !$0.isResume }) { awaitingResume = true }
        approvalNeeded = nil
    }

    /// The approval hold's one release (#112), for the banner's Allow and for a row's Allow of the held binding. It checks the
    /// agent again: when it changed, Allow is refused and the hold ends as Not Now ends it. Otherwise, in one step, the key
    /// is approved, the hold clears, the turns its check stopped resume in order, and the queue runs, unless Stop's hold
    /// stands: then everything waits for Run on. Invariant: `approvalNeeded` is never left set with its key approved.
    private func releaseApproval(_ approval: AgentChatApproval) -> (refusal: String?, started: [AgentChatScheduler.Entry]) {
        if let refusal = admitBinding(expecting: approval.bindingKey) {
            endApprovalHold()
            refreshStatusAndNotify()
            return (refusal, [])
        }
        lastTerminalStatus = .idle
        keyApprovedBindings.insert(approvalKey(approval.bindingKey))
        approvalNeeded = nil
        resumeApprovalStoppedRuns()
        var started: [AgentChatScheduler.Entry] = []
        if !awaitingResume {
            // Allow is a creator action: what it releases carries its epoch.
            for item in scheduler.queued { entryEpochs[item.id] = stopEpoch }
            started = scheduleReleased()
        }
        launch(started)
        refreshStatusAndNotify()
        return (nil, started)
    }

    private func restorePersistedQueuedTurns() {
        let queuedTurns = (project.agentThread?.turns ?? []).filter { $0.state == .queued }
        guard !queuedTurns.isEmpty else { return }
        for turn in queuedTurns {
            let scope = AgentChatScope.resolve(request: turn.request, in: project, defaultClipID: openClipID)
            // Saved requests take fresh acceptance numbers in file order before any new send (#112); none are written back,
            // and a number an earlier session left on an in-memory row means nothing to this one.
            var request = turn.request
            request.acceptance = nextSequence()
            rowAcceptance[turn.id] = request.acceptance
            pendingRequests[turn.id] = .init(request: request, turnID: turn.id)
            entryEpochs[turn.id] = stopEpoch
            scheduler.enqueueWithoutScheduling(.init(id: turn.id, request: request, scope: scope), order: request.acceptance)
        }
        awaitingResume = true
    }

    private func syncPromotionHold() {
        scheduler.holdsPromotion = approvalNeeded != nil || awaitingResume
    }

    /// A check found metered billing on this unapproved thread: nothing new starts until Allow (#112).
    private func awaitApproval(_ approval: AgentChatApproval) {
        guard approvalNeeded == nil else { return }
        approvalNeeded = approval
    }

    /// Once nothing waits for approval, the banner and the hold go; the next request checks again.
    private func clearApprovalIfIdle() {
        guard approvalNeeded != nil, !hasApprovalWaiters else { return }
        approvalNeeded = nil
    }

    /// Whether a check's approval blocker is already answered: Allow can land while the check runs.
    private func isAnswered(_ blocker: Status) -> Bool {
        if case .approvalRequired = blocker { return keyApproved }
        return false
    }

    /// A check's result read together with the thread's approval hold, on the actor, as admission, promotion and each step
    /// boundary see it (#112). While the thread needs approval nothing new starts, even when this request's own check found
    /// plan billing; an approval Allow already answered starts it.
    private func heldBlocker(_ blocker: Status?) -> Status? {
        if let blocker, isAnswered(blocker) { return nil }
        if blocker == nil, let held = approvalNeeded, !keyApproved { return .approvalRequired(held) }
        return blocker
    }

    /// Frees an entry's slot. Its followers start only while nothing holds the queue.
    private func releaseSlot(_ id: String) -> [AgentChatScheduler.Entry] {
        if approvalNeeded == nil && !awaitingResume { return stopReleased(id) }
        scheduler.stopWithoutScheduling(id: id)
        return []
    }

    /// The aim a steer handed back from `live` keeps (#112): its own, otherwise the steered turn's, so Edit sends it to the
    /// same clip whatever is open then.
    private static func handBackAim(_ live: LiveRun, own: AgentAim?) -> AgentAim? {
        own ?? live.run.turn.request.aim ?? live.run.scope.clipID.map { AgentAim.clip($0) }
    }

    private func refuseSteer(_ item: AgentTurn.Request, from live: LiveRun, reason: String) {
        var item = item
        item.aim = Self.handBackAim(live, own: item.aim)
        refuse(item, reason: reason)
    }

    /// A local server with no model selected (#139); the composer never offers Send then, and this is its backstop.
    public static let needsModelReason = "Choose a model for this local server in Settings › AI."
    public static let chatFullReason = "This chat is full. Start a new chat or remove queued requests."
    /// A request or steer a stop (or its caller's cancellation) caught before it went out comes back with this (#112).
    public static let stoppedBeforeSentReason = "Stopped before this went out, so nothing was sent. Send it again."
    /// A request whose connector check failed comes back with this in the quote (#112).
    public static let checkFailedReason = "The agent couldn't take this, so nothing was sent. Send it again."
    /// A steer its turn left when it ended with a question (#114 I6): the question comes first.
    public static let askedFirstReason = "The agent asked a question first. Answer it, or send this again."
    public static let staleResumeReason = "This request is no longer in the chat history, so it can't resume. Send it again to start over."

    /// Rows history retention must keep whole: a resume's row from the moment Resume is accepted until its run ends,
    /// and every running turn's row. Every save of this thread passes them, the app's edits included.
    public var pinnedTurnIDs: Set<String> {
        Set(resumingRuns.values.map(\.run.turn.id)).union(activeRuns.values.map(\.run.turn.id))
    }

    /// A request refused after `send` returned, as when its preflight can't save it while it waits. The app quotes it
    /// with its reason and its own Edit and Dismiss; it never shares a status with other turns, and no request is both
    /// refused here and kept as a saved row. `key` names the request for as long as the app shows it, and `sequence` is
    /// the order the chat accepted it in (#112).
    public struct RefusedRequest: Equatable, Sendable {
        public let request: AgentTurn.Request
        public let reason: String
        public let key: String
        public let sequence: UInt64
        /// The saved queued row this request came from, if any, so a reload that brings that row back can keep one copy.
        public let sourceTurnID: String?
        /// The project the saved row belonged to. A reload drops the refusal only when this project brings that same request back.
        public let sourceProjectID: String?

        public init(request: AgentTurn.Request, reason: String, key: String, sequence: UInt64, sourceTurnID: String? = nil,
                    sourceProjectID: String? = nil) {
            self.request = request
            self.reason = reason
            self.key = key
            self.sequence = sequence
            self.sourceTurnID = sourceTurnID
            self.sourceProjectID = sourceProjectID
        }
    }

    private var refusedRequests: [RefusedRequest] = []
    private var acceptanceClock: UInt64 = 0

    /// The next number in the order the chat accepts requests in (#112). The app takes one for a request refused before
    /// it was accepted, so everything handed back shares one order.
    public func nextSequence() -> UInt64 {
        acceptanceClock &+= 1
        return acceptanceClock
    }

    private func accepted(_ request: AgentTurn.Request) -> AgentTurn.Request {
        var request = request
        if request.acceptance == nil { request.acceptance = nextSequence() }
        return request
    }

    /// The requests refused since the last call, in the order the chat accepted them.
    public func takeRefusedRequests() -> [RefusedRequest] {
        defer { refusedRequests.removeAll() }
        return refusedRequests.enumerated().sorted { ($0.element.sequence, $0.offset) < ($1.element.sequence, $1.offset) }.map(\.element)
    }

    private func refuse(_ request: AgentTurn.Request, reason: String, sourceTurnID: String? = nil) {
        let sequence = request.acceptance ?? nextSequence()
        refusedRequests.append(.init(request: request, reason: reason, key: "request-\(sequence)", sequence: sequence,
                                     sourceTurnID: sourceTurnID, sourceProjectID: sourceTurnID == nil ? nil : project.id))
    }

    /// Drops a waiting request and every earlier row id it was known by (r25 E7).
    @discardableResult
    private func removePendingRequest(forKey id: String) -> PendingRequest? {
        turnAliases.removeValue(forKey: id)
        return pendingRequests.removeValue(forKey: id)
    }

    /// Saves a queued row for a request waiting in the queue. False means the chat can't hold it.
    private func persistQueuedRequest(_ requestID: String, createdAt: Date? = nil,
                                      events: [AgentTurn.Event] = [], offers: [AgentTurn.Offer] = []) -> Bool {
        guard let pending = pendingRequests[requestID] else { return false }
        // A row an Undo or a sync removed while the request was promoted or checking is saved again under its own ID (r17 R3),
        // so a held request never lives only in memory. Only a queued row counts as saved (r23 C2): any other row under that
        // ID is saved again as queued, since the request waits.
        if let saved = pending.turnID,
           project.agentThread?.turns.contains(where: { $0.id == saved && $0.state == .queued }) == true { return true }
        let turnID = pending.turnID ?? allocateTurnID()
        let queuedTurn = AgentTurn(id: turnID, createdAt: createdAt ?? now(), request: pending.request,
                                   connector: connector.id.rawValue, model: model, state: .queued,
                                   offers: offers, events: events)
        // The file keeps the one waiting order (#112, r20 Z3): the row goes before the saved row of the next waiting request
        // accepted after it, queued, promoted or in its check.
        let mine = pending.request.acceptance ?? .max
        let before = (scheduler.running + scheduler.queued).compactMap { entry -> (UInt64, String)? in
            guard entry.id != requestID, let other = pendingRequests[entry.id], let row = other.turnID,
                  let number = other.request.acceptance, number > mine else { return nil }
            return (number, row)
        }.min { $0.0 < $1.0 }?.1
        guard (try? save(queuedTurn, queuedBefore: before, notify: false)) != nil else { return false }
        pendingRequests[requestID]?.turnID = turnID
        rowAcceptance[turnID] = pending.request.acceptance
        onChange?()
        return true
    }

    /// The gate's one settle (#112), for an entry the gate refused before it was admitted. A resume (Continue or an approval
    /// resume) leaves its turn stopped. A request Stop caught goes back to the held queue at its arrival place, saved behind
    /// Run on (an answer keeps its question), or into the quote with the stopped-before-sent reason when the chat can't hold
    /// it; one Run on released after that Stop starts again at once instead. A request its caller cancelled touches nothing
    /// else and sets no hold: it leaves with its saved row and comes back in the quote (#114 A6). Returns what starts in its
    /// place.
    private func settleGated(_ id: String, byStop: Bool) -> [AgentChatScheduler.Entry] {
        if resumingRuns.removeValue(forKey: id) != nil { return releaseSlot(id) }
        guard pendingRequests[id] != nil else { return releaseSlot(id) }
        guard byStop else {
            let next = releaseSlot(id)
            if let pending = removePendingRequest(forKey: id) {
                if let turnID = pending.turnID { removePersistedQueuedTurn(turnID) }
                refuse(pending.request, reason: Self.stoppedBeforeSentReason, sourceTurnID: pending.turnID)
            }
            endHoldIfNoVisibleRows()
            return next
        }
        let released = entryEpochs[id] == stopEpoch
        scheduler.requeueFront(id: id)
        if !released { awaitingResume = true }
        let started = released ? scheduleReleased() : []
        if !started.contains(where: { $0.id == id }) && !persistQueuedRequest(id) {
            _ = scheduler.removeQueuedWithoutScheduling(id: id)
            if let pending = removePendingRequest(forKey: id) { refuse(pending.request, reason: Self.stoppedBeforeSentReason, sourceTurnID: pending.turnID) }
            endHoldIfNoVisibleRows()
        }
        return started
    }

    /// The Run-on hold stands only over a visible row (#112): once the last one goes, the hold ends, and a resume held
    /// behind it (a Continue) is dropped, its turn an ordinary stopped row, as Stop drops one.
    private func endHoldIfNoVisibleRows() {
        guard awaitingResume, !scheduler.queued.contains(where: { !$0.isResume }) else { return }
        dropHeldResumes()
        awaitingResume = false
    }

    private func dropHeldResumes() {
        for entry in scheduler.queued where entry.isResume {
            guard scheduler.removeQueuedResume(id: entry.id) else { continue }
            resumingRuns.removeValue(forKey: entry.id)
        }
    }

    private func removePersistedQueuedTurn(_ turnID: String) {
        guard let nextProject = try? AgentTurns.removeQueued(project, turnId: turnID, pinned: pinnedTurnIDs),
              nextProject != project else { return }
        project = nextProject
        projectRevision &+= 1
    }

    public func updateProject(_ live: Project) {
        guard live.id == project.id else { return }
        if live != project {
            project = live
            projectRevision &+= 1
        }
    }

    /// Every state a request the session owns can be in once it has started (#112): the one list the reload owner and its
    /// table test walk. A state added here needs its own case in `liveTurnIDs(in:)`, so it can't be missed there.
    public enum StartedState: CaseIterable, Sendable {
        case checking, promoted, running, resuming, approvalStopped, resumable
    }

    /// The turn IDs of the requests the session owns in `state`, read from the session's own state.
    public func liveTurnIDs(in state: StartedState) -> Set<String> {
        func turnID(_ requestID: String) -> String? { pendingRequests[requestID]?.turnID ?? resumingRuns[requestID]?.run.turn.id }
        switch state {
        case .checking: return Set(preflightingIDs.compactMap(turnID))
        case .promoted:
            return Set(scheduler.running.filter { !isEntryRunning($0.id) }.compactMap { turnID($0.id) })
        case .running: return Set(activeRuns.values.map(\.run.turn.id))
        case .resuming: return Set(resumingRuns.values.map(\.run.turn.id))
        case .approvalStopped: return Set(approvalStoppedRuns.map(\.run.turn.id))
        case .resumable: return Set(resumableRuns.map(\.run.turn.id))
        }
    }

    /// The reload owner's single live set (#112): every turn the session still owns in a started state.
    public var liveTurnIDs: Set<String> {
        StartedState.allCases.reduce(into: Set<String>()) { $0.formUnion(liveTurnIDs(in: $1)) }
    }

    /// An explicit document reload (File › Revert, #112), its one owner.
    ///
    /// Invariant: after a reload, every request the session still owns (`liveTurnIDs`, every started state) keeps its live
    /// row exactly once; the not-started queue is in acceptance order; and no request is sent twice.
    ///
    /// The live rows are recorded again into the reloaded file, which gets the chat thread back if it had none; a live row
    /// the file can't take ends its owner instead of leaving it without a row. Queued
    /// requests haven't started, so they aren't live: the queue is rebuilt from the file's queued rows in file order,
    /// reusing a waiting request's own payload when its row matches, then any request that was waiting unheld and that the
    /// file doesn't have, in its current order (a held set is replaced by the file's). A request the session already knew
    /// keeps its acceptance number, and a row it numbered before and removed gets that number back; a row new to it takes a
    /// fresh one after every known number, in file order, and the saved waiting rows follow that order (r21 A1). The rebuilt queue waits behind Run on.
    public func reloadProject(_ live: Project) {
        guard live.id == project.id else { return }
        let liveIDs = liveTurnIDs
        let held = scheduler.holdsPromotion
        let liveThread = project.agentThread
        let liveRows = (liveThread?.turns ?? []).filter { liveIDs.contains($0.id) }
        // What the file says already ran, read as opened (r24 D6): recording the live rows into it can evict an old finished
        // row under the 200-row cap, and that row is the evidence.
        let ranInFile = Dictionary((live.agentThread?.turns ?? []).filter { $0.state != .queued }.map { ($0.id, $0.request) },
                                   uniquingKeysWith: { first, _ in first })
        updateProject(live)
        if project.agentThread == nil, !liveRows.isEmpty {
            project.agentThread = AgentThread(id: liveThread?.id ?? threadID, mode: liveThread?.mode ?? mode)
        }
        for row in liveRows {
            if let thread = project.agentThread, let fileRow = thread.turns.first(where: { $0.id == row.id }), fileRow != row {
                // The file's row is older than the live one. A queued or running row takes the live checkpoint as usual;
                // a pending or ended one (saved before an answer or a Continue) is put back in place, as a resume is.
                let next = fileRow.state == .queued || fileRow.state == .running
                    ? try? AgentTurns.record(row, in: project, threadId: thread.id, pinned: pinnedTurnIDs)
                    : try? AgentTurns.resume(row, in: project, pinned: pinnedTurnIDs)
                if let next {
                    project = next
                    projectRevision &+= 1
                }
            } else if let thread = project.agentThread, !thread.turns.contains(where: { $0.id == row.id }),
                      let next = try? AgentTurns.record(row, in: project, threadId: thread.id, pinned: pinnedTurnIDs) {
                project = next
                projectRevision &+= 1
            }
            // An owner never runs on without a row: one the file can't take at all ends.
            if project.agentThread?.turns.contains(where: { $0.id == row.id }) != true { endOwner(ofTurn: row.id) }
        }
        // Waiting requests: the file's queued rows in file order, then the rest in their current order.
        var waiting: [String: String] = [:]
        var aliased: [String: String] = [:]
        var current: [String] = []
        for entry in scheduler.queued where !entry.isResume {
            guard scheduler.removeQueuedWithoutScheduling(id: entry.id), let pending = pendingRequests[entry.id] else { continue }
            if let turnID = pending.turnID { waiting[turnID] = entry.id }
            for alias in turnAliases[entry.id] ?? [] { aliased[alias] = entry.id }
            current.append(entry.id)
        }
        // Acceptance numbers are given once per request and never renumbered (r21 A1): a request the session already holds
        // keeps its own, as do a promoted check and the steers still on a run; a row it numbered before and removed gets its
        // number back; a row new to the session takes a fresh number after every known one, in file order.
        var order: [String] = []
        var fresh: Set<String> = []
        var fileRows: [String: AgentTurn.Request] = [:]
        for turn in (project.agentThread?.turns ?? []) where turn.state == .queued && !liveIDs.contains(turn.id) {
            // A row ID names one request (r25 E7). A legacy `t<N>` ID can repeat across versions, so there it is the same
            // request only with the same text: another request's row leaves the waiter to be saved again under a fresh ID.
            var matched = waiting.removeValue(forKey: turn.id)
            if let id = matched, AgentTurnIDs.isLegacy(turn.id), pendingRequests[id]?.request.text != turn.request.text {
                pendingRequests[id]?.turnID = nil
                turnAliases[id, default: []].insert(turn.id)
                matched = nil
            }
            // A waiter saved again under a fresh ID finds its earlier row (r25 E7, II1): it takes that row back.
            if matched == nil, let id = aliased[turn.id], !order.contains(id), pendingRequests[id]?.request.text == turn.request.text {
                aliased.removeValue(forKey: turn.id)
                if let fresh = pendingRequests[id]?.turnID {
                    waiting.removeValue(forKey: fresh)
                    if fresh != turn.id { turnAliases[id, default: []].insert(fresh) }
                }
                matched = id
            }
            // A new entry never takes an ID another request holds (r25 E7).
            let requestID = matched ?? (pendingRequests[turn.id] == nil && !scheduler.holds(turn.id) ? turn.id : allocateRequestID())
            let known = pendingRequests[requestID]?.request
            // A reopened row is an ordinary request: what only the session knew about it (an answer, a steer's row) goes.
            var request = known ?? turn.request
            if known?.acceptance == nil { request.acceptance = rowAcceptance[turn.id] }
            pendingRequests[requestID] = .init(request: request, turnID: turn.id)
            if request.acceptance == nil { fresh.insert(requestID) }
            order.append(requestID)
            fileRows[turn.id] = turn.request
        }
        // The file wins (#112): a row it brings back as held replaces a refusal of that same saved row not yet handed back,
        // so the request is never both quoted and runnable. Matched by the row's ID, never by text.
        refusedRequests.removeAll { item in
            guard item.sourceProjectID == live.id, let id = item.sourceTurnID, let row = fileRows[id] else { return false }
            return Self.ran(item.request, as: row, rowID: id)
        }
        // A request that was waiting unheld and that the file doesn't have keeps its place after the file's rows, saved
        // again; a held one the file dropped leaves with it, since the file's held set replaces the old one.
        // It keeps its row's ID (r22 B6): a later reload to a file that has that row finds the same request, so one request
        // never gets two rows. Whether it is saved again goes by its row missing from the file.
        var missing: Set<String> = []
        for requestID in current where !order.contains(requestID) {
            guard let pending = pendingRequests[requestID] else { continue }
            if held { removePendingRequest(forKey: requestID); continue }
            // The file wins (r23 C2): a row it has under the request's ID that isn't queued means the request ran in that
            // version, so it leaves the queue without going out again or coming back in the quote. Only when that row is this
            // request (r24 D4): IDs repeat across a document's versions, so another request's row under the same ID leaves
            // this one waiting, saved again under a fresh ID.
            // r25 E7: a row ID names one request; only a legacy `t<N>` ID, which can repeat, also needs the same text. An
            // earlier row ID of a request saved again under a fresh one counts too.
            if let row = pending.turnID, let ran = ranInFile[row] {
                if Self.ran(pending.request, as: ran, rowID: row) {
                    removePendingRequest(forKey: requestID)
                    continue
                }
                pendingRequests[requestID]?.turnID = nil
                turnAliases[requestID, default: []].insert(row)
            }
            if let aliases = turnAliases[requestID], aliases.contains(where: { alias in
                ranInFile[alias].map { Self.ran(pending.request, as: $0, rowID: alias) } == true
            }) {
                removePendingRequest(forKey: requestID)
                continue
            }
            missing.insert(requestID)
            order.append(requestID)
        }
        for requestID in order {
            guard var pending = pendingRequests[requestID] else { continue }
            if fresh.contains(requestID) || pending.request.acceptance == nil {
                pending.request.acceptance = nextSequence()
                pendingRequests[requestID] = pending
                if let turnID = pending.turnID { rowAcceptance[turnID] = pending.request.acceptance }
            }
            entryEpochs[requestID] = stopEpoch
            let scope = AgentChatScope.resolve(request: pending.request, in: project, defaultClipID: openClipID)
            scheduler.enqueueWithoutScheduling(.init(id: requestID, request: pending.request, scope: scope), order: pending.request.acceptance)
            if pending.turnID == nil || missing.contains(requestID), !persistQueuedRequest(requestID) {
                _ = scheduler.removeQueuedWithoutScheduling(id: requestID)
                removePendingRequest(forKey: requestID)
                refuse(pending.request, reason: Self.chatFullReason, sourceTurnID: pending.turnID)
            }
        }
        // The saved order is acceptance order (r21 A1): waiting rows the file has in another order take this one. Only a
        // reorder of the same rows, so none is dropped.
        let ordered = queuedTurnIDs
        if let thread = project.agentThread {
            let saved = thread.turns.filter { $0.state == .queued }.map(\.id)
            if saved != ordered && Set(saved) == Set(ordered) {
                project = AgentTurns.replacingQueuedRows(project, with: ordered.compactMap { id in thread.turns.first { $0.id == id } },
                                                         thread: thread)
                projectRevision &+= 1
            }
        }
        awaitingResume = !scheduler.queued.isEmpty
        endHoldIfNoVisibleRows()
        finishIdleIfNeeded()
        refreshStatusAndNotify()
    }

    /// Whether the saved row `rowID`, whose request is `row`, is `request` having run (r25 E7). A row ID names one request;
    /// a legacy `t<N>` ID can repeat across a document's versions, so there the text must match too. The aim isn't
    /// compared: a steer can move a run's aim, even to another clip.
    public static func ran(_ request: AgentTurn.Request, as row: AgentTurn.Request, rowID: String) -> Bool {
        !AgentTurnIDs.isLegacy(rowID) || request.text == row.text
    }

    /// A live row the reloaded file can't take: its owner ends rather than run on without a row (#112).
    private func endOwner(ofTurn turnID: String) {
        approvalStoppedRuns.removeAll { $0.run.turn.id == turnID }
        resumableRuns.removeAll { $0.run.turn.id == turnID }
        stop(turnID: turnID)
    }

    /// Returns the reason when the request is refused inline and nothing was queued or sent. `onAccepted` runs once the
    /// request is admitted, queued or started.
    ///
    /// An answer is an ordinary request that carries its question (#114 round 8): `answering` is a question card's own turn,
    /// and the card's answer answers it while it is open. Without a card, a request answers only when its scope overlaps
    /// exactly one open question and nothing waits on that question's scope. A skill, a style kit or a new turn
    /// (`startsNewTurn`, an edit sent from Notes) never answers: it is its own request.
    @discardableResult
    public func send(_ request: AgentTurn.Request, startsNewTurn: Bool = false, answering card: TurnKey? = nil,
                     onAccepted: () -> Void = {}) async -> String? {
        // A cancelled caller never enqueues. Cancellation can arrive from another thread at any moment, even without
        // a suspension, so this is checked again right before admitting the request and once more after launch.
        guard !Task.isCancelled else { return nil }
        let shouldWait = !isRunning
        var stamped = accepted(request)
        stamped.aim = stamped.aim ?? .clip(openClipID)
        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)
        // Bound now, while the creator sees the question (#114 XM4); whether it still carries it is decided as it goes out.
        let answers = startsNewTurn || stamped.skill != nil || stamped.styleKit != nil ? nil : question(answeredBy: scope, card: card)

        // Cancellation can arrive from another thread while the scope resolves: check again before admitting it.
        guard !Task.isCancelled else { return nil }
        // The idle → busy edge reads the provider; a send while the queue is held is saved without it (#112).
        if approvalNeeded == nil && !awaitingResume, let refusal = admitBinding() { return refusal }
        // A new request to an idle chat leaves what stopped before it behind.
        if !isBusy && approvalNeeded == nil && !awaitingResume { workPeriod &+= 1 }
        let requestID = allocateRequestID()
        // The live view's clip, or Full Take when none is open: never the first selected clip (review 3c).
        pendingRequests[requestID] = .init(request: stamped, turnID: nil, answers: answers,
                                           clock: context.clipID.map(RequestClock.clip) ?? .fullTake)
        entryEpochs[requestID] = stopEpoch
        let entry = AgentChatScheduler.Entry(id: requestID, request: stamped, scope: scope)
        let started: [AgentChatScheduler.Entry]
        if approvalNeeded != nil || awaitingResume {
            // Nothing new starts while the thread needs spending approval or the saved queue waits for Run on.
            scheduler.enqueueWithoutScheduling(entry, order: stamped.acceptance)
            started = []
        } else {
            scheduler.enqueueWithoutScheduling(entry, order: stamped.acceptance)
            started = scheduleReleased()
        }
        if !started.contains(where: { $0.id == requestID }) && !persistQueuedRequest(requestID) {
            // Never keep a queued request that would vanish on close: refuse it before anything is sent.
            _ = scheduler.removeQueuedWithoutScheduling(id: requestID)
            removePendingRequest(forKey: requestID)
            launch(started)
            refreshStatusAndNotify()
            return Self.chatFullReason
        }
        launch(started)
        refreshStatusAndNotify()
        onAccepted()
        if shouldWait && started.contains(where: { $0.id == requestID }) {
            await waitForEntry(requestID: requestID, scope: scope)
        } else if Task.isCancelled {
            // A parallel or queued submission gets the first one's cancellation handling. Its launched task can't
            // run before this main-actor code returns, so it stops before anything is sent. The caller's cancellation
            // touches only its own request: one still queued leaves with its saved row and comes back in the quote (#114 A6).
            cancelForCaller(id: requestID)
        }
        return nil
    }

    /// Ollama and LM Studio have no default model: chat with one needs a selected model, whatever the server reports.
    public static func needsModel(_ id: ConnectorID, model: String) -> Bool {
        id.isLocalServer && model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The open question a request accepted now answers (#114 XM4, #112): the card's own while it is open; without a card,
    /// the one open question the request's scope overlaps, when it is the only one, nothing waits on its scope and no run
    /// answers it (r21 A3).
    private func question(answeredBy scope: AgentChatScope, card: TurnKey?) -> AskedQuestion? {
        let open = openQuestions
        if let card { return open.first { $0.turn == card }.map { AskedQuestion(turn: $0.turn, question: $0.question) } }
        let overlapping = open.filter { $0.scope.overlaps(scope) }
        guard overlapping.count == 1, let only = overlapping.first, !hasWaitingRequests(in: only.scope),
              !hasRunningRequests(in: only.scope), answeringScope(for: only.turn) == nil else { return nil }
        return AskedQuestion(turn: only.turn, question: only.question)
    }

    /// `send` with the whole refusal (#112).
    public func submit(_ request: AgentTurn.Request, startsNewTurn: Bool = false, answering card: TurnKey? = nil,
                       onAccepted: () -> Void = {}) async -> Refusal? {
        await send(request, startsNewTurn: startsNewTurn, answering: card, onAccepted: onAccepted).map { Refusal(reason: $0) }
    }

    /// `steer` with the whole refusal (#112); a steer with no running turn to steer is sent, possibly as an answer.
    public func submitSteer(_ request: AgentTurn.Request, onAccepted: () -> Void = {}) async -> Refusal? {
        await steer(request, onAccepted: onAccepted).map { Refusal(reason: $0) }
    }

    /// Returns the reason when the request is refused inline and nothing was queued or sent.
    @discardableResult
    public func steer(_ request: AgentTurn.Request, onAccepted: () -> Void = {}) async -> String? {
        // A cancelled caller never adds work, to a running turn or to the queue.
        guard !Task.isCancelled else { return nil }
        var stamped = request
        if stamped.aim == nil, let open = openClipID { stamped.aim = .clip(open) }
        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)
        if let target = steeringTarget(for: scope) {
            // The steer's aimed row is recorded now, while the creator can still act on it (#114 V3).
            target.pendingSteering.append(.init(request: accepted(request), row: Self.aimedChange(request.aim, in: project)))
            onAccepted()
            return nil
        }
        return await send(request, onAccepted: onAccepted)
    }

    /// Whether a request that is running or checking could still publish over this change's clips, or the change belongs to a
    /// turn that still runs, whatever clip a steer moved that turn to: deciding on it would end the turn's row under it. The
    /// change card acts on any other change while other clips' turns run (#110 under #112).
    public func mayPublishOver(turnID: String, changeID: String) -> Bool {
        let scope = AgentChatScope.resolve(request: .init(text: "", aim: .change(turnID, change: changeID)), in: project)
        return liveTurnIDs(in: .running).contains(turnID) || scheduler.running.contains { $0.scope.overlaps(scope) }
    }

    @discardableResult
    public func removeQueued(id: String) -> Bool {
        let removed: Bool
        let started: [AgentChatScheduler.Entry]
        if awaitingResume {
            removed = scheduler.removeQueuedWithoutScheduling(id: id)
            started = []
        } else {
            let result = scheduler.removeQueued(id: id)
            removed = result.removed
            started = result.started
        }
        guard removed else { return false }
        if let pending = removePendingRequest(forKey: id), let turnID = pending.turnID {
            removePersistedQueuedTurn(turnID)
        }
        // A removed resume leaves its turn an ordinary stopped row (#112).
        resumingRuns.removeValue(forKey: id)
        entryEpochs.removeValue(forKey: id)
        endHoldIfNoVisibleRows()
        clearApprovalIfIdle()
        launch(started + scheduleReleased())
        refreshStatusAndNotify()
        finishIdleIfNeeded()
        return true
    }

    /// Run on (#112): the saved queue's one action. It carries the key of the binding its header named, and is refused when
    /// the agent changed since, so the header shows the new one.
    @discardableResult
    public func resumeQueued(binding expected: String? = nil) -> String? {
        guard awaitingResume else { return nil }
        if approvalNeeded == nil, let refusal = admitBinding(expecting: expected) {
            refreshStatusAndNotify()
            return refusal
        }
        awaitingResume = false
        // Run on is a creator action (#112): everything it releases carries its epoch, a Stop-caught check that is still
        // unwinding included, so that check's settle starts it again instead of holding it.
        for id in stopHeldIDs { entryEpochs[id] = stopEpoch }
        for item in scheduler.queued {
            entryEpochs[item.id] = stopEpoch
            if let pending = pendingRequests[item.id] {
                let scope = AgentChatScope.resolve(request: pending.request, in: project, defaultClipID: openClipID)
                scheduler.updateQueuedEntry(id: item.id, scope: scope)
            }
        }
        guard approvalNeeded == nil else {
            refreshStatusAndNotify()
            return nil
        }
        let started = scheduleReleased()
        launch(started)
        refreshStatusAndNotify()
        return nil
    }

    /// The composer's Stop (#112): one press reaches idle. Running and checking requests stop, and queued requests stay
    /// saved behind the queue header's Run on, so nothing more goes to the agent. A question ended its turn, so Stop leaves
    /// it open (#114). A Stop with nothing busy does nothing.
    ///
    /// Every owner transition happens in one step before anything notifies: the stop epoch moves on (so the gate refuses
    /// everything authorized before it, wherever it is between owners), the queue's hold is set, every run is marked
    /// stopping and every check is caught. Then the chat notifies once.
    public func stop() {
        guard isBusy else { return }
        stopEpoch &+= 1
        // A held resume is dropped: its turn stays an ordinary stopped row.
        dropHeldResumes()
        // Turns a check stopped for approval become ordinary stopped rows, so a later Allow never revives a turn from before
        // this Stop. Continue keeps them: it is the creator's own later action.
        approvalStoppedRuns.removeAll()
        if !scheduler.queued.isEmpty { awaitingResume = true }
        for id in preflightingIDs {
            preflightStoppingIDs.insert(id)
            stopHeldIDs.insert(id)
            preflightTasks[id]?.cancel()
        }
        for live in activeRuns.values {
            live.stopping = true
            live.activeHarness?.stop()
            live.harnessTask?.cancel()
            live.task?.cancel()
        }
        cancelScopeWaits()
        clearApprovalIfIdle()
        refreshStatusAndNotify()
        finishIdleIfNeeded()
    }

    /// The chat can't write its project now (r25 E1): work in flight stops at once, as Stop does, before any further step,
    /// send or charge, and waiting work goes behind Run on. A request admitted but not yet sent waits again at its place
    /// behind Run on, with its row, rather than in the quote, and a Continue keeps its checkpoint. True when it stopped
    /// anything.
    /// Replaces the held resume for this turn, or appends it, so two pauses keep both (WRITABILITY3).
    private func recordResumable(_ live: LiveRun, failed: Bool = false) {
        // A failure is never a hold, even when the project stopped being writable as it was saved.
        if failed { live.heldForWrite = false }
        live.failed = failed
        live.stoppedIn = workPeriod
        if let index = resumableRuns.firstIndex(where: { $0.run.turn.id == live.run.turn.id }) {
            resumableRuns[index] = live
        } else {
            resumableRuns.append(live)
        }
    }

    /// The one rule for what Continue covers. A turn held because the chat couldn't write its project keeps its checkpoint and
    /// its Continue until it resumes (r25 E1, JJ6). A turn that ran out of steps or was blocked keeps it until the creator
    /// sends something new instead. A failed turn belongs to Try Again: it is covered only while its failure is what the chat
    /// shows, and never because Continue is there for another turn.
    private func continueCovers(_ live: LiveRun) -> Bool {
        guard live.failed else { return live.heldForWrite || live.stoppedIn == workPeriod }
        switch lastTerminalStatus {
        case .failed, .modelUnavailable:
            return live.stoppedIn == workPeriod && !resumableRuns.contains { !$0.failed && continueCovers($0) }
        default: return false
        }
    }

    /// Resumes in scheduler order: running, then queued, then any the scheduler no longer lists.
    private func orderedResumes() -> [LiveRun] {
        var ordered: [LiveRun] = []
        var seen = Set<String>()
        for entry in scheduler.running + scheduler.queued {
            if let live = resumingRuns[entry.id], seen.insert(entry.id).inserted { ordered.append(live) }
        }
        for (id, live) in resumingRuns where seen.insert(id).inserted { ordered.append(live) }
        return ordered
    }

    @discardableResult
    public func pauseForUnwritable() -> Bool {
        // A resume waiting or in its check keeps its checkpoint and its Continue (JJ6), though Stop drops it.
        // Every one of them is kept: Stop clears the scheduler's copies, so they are snapshotted first (WRITABILITY3).
        let waitingResumes = orderedResumes()
        for live in waitingResumes { live.heldForWrite = true }
        for live in activeRuns.values { live.heldForWrite = true }
        let busy = isBusy
        if busy {
            stop()
        } else {
            if scheduler.queued.contains(where: { !$0.isResume }), !awaitingResume {
                awaitingResume = true
                refreshStatusAndNotify()
            }
            finishIdleIfNeeded()
        }
        for live in waitingResumes { recordResumable(live) }
        if !waitingResumes.isEmpty { refreshStatusAndNotify() }
        return busy
    }

    public func close() {
        // Closing is the strongest stop: nothing authorized before it goes on (#112).
        stopEpoch &+= 1
        for id in preflightingIDs {
            preflightStoppingIDs.insert(id)
            preflightTasks[id]?.cancel()
        }
        for live in activeRuns.values {
            live.stopping = true
            live.activeHarness?.stop()
            live.harnessTask?.cancel()
            live.task?.cancel()
        }
        cancelScopeWaits()
        resumingRuns.removeAll()
        resumableRuns.removeAll()
        approvalStoppedRuns.removeAll()
        pendingRequests.removeAll()
        turnAliases.removeAll()
        callerCancelledIDs.removeAll()
        stopHeldIDs.removeAll()
        entryEpochs.removeAll()
        // A question's card lives only in the session that asked it (#114); the schema keeps no question.
        questions.removeAll()
        answeredQuestions.removeAll()
        approvalNeeded = nil
        awaitingResume = false
        scheduler.close()
        lastTerminalStatus = .idle
        refreshStatusAndNotify()
        finishIdleIfNeeded()
    }

    public func stop(turnID: String) {
        if let live = activeRuns.values.first(where: { $0.run.turn.id == turnID }) {
            live.stopping = true
            live.activeHarness?.stop()
            live.harnessTask?.cancel()
            live.task?.cancel()
            cancelScopeWaits(requestID: live.run.requestID)
            refreshStatusAndNotify()
        }
    }

    /// Answers the thread's spending approval (#112). Allow approves the thread for the agent the banner showed, resumes in
    /// the order they stopped the turns its check stopped, then runs the queue in order; a turn the creator stopped stays
    /// stopped. Not Now ends the hold and drops nothing. Returns the reason when Allow is refused because the agent changed.
    @discardableResult
    public func respond(to approval: AgentChatApproval, allow: Bool) async -> String? {
        // Another clip can still be checking its connector when the creator answers; the answer
        // applies to the thread, so it must not wait for that check or be dropped by it.
        guard approvalNeeded == approval, approval.threadID == threadID else { return nil }
        guard allow else {
            endApprovalHold()
            refreshStatusAndNotify()
            return nil
        }
        // Allow is the edge that releases held work: it carries the binding the banner showed (#112).
        let released = releaseApproval(approval)
        if let refusal = released.refusal { return refusal }
        for entry in released.started {
            await waitForEntry(requestID: entry.id, scope: entry.scope)
        }
        return nil
    }

    /// Puts each turn a check stopped for approval at the front of the queue, in the order they stopped, ahead of every
    /// queued request. One whose row left the history is refused as a stale Resume, as `resume` refuses it.
    private func resumeApprovalStoppedRuns() {
        let stopped = approvalStoppedRuns
        approvalStoppedRuns.removeAll()
        var resumes: [LiveRun] = []
        for live in stopped {
            resumableRuns.removeAll { $0.run.turn.id == live.run.turn.id }
            guard let current = project.agentThread?.turns.first(where: { $0.id == live.run.turn.id }) else {
                refuse(live.run.turn.request, reason: Self.staleResumeReason)
                continue
            }
            live.run.turn = current
            dropWaitingPictures(live)
            syncResumeScope(live)
            resumes.append(live)
        }
        for live in resumes.reversed() {
            resumingRuns[live.run.requestID] = live
            entryEpochs[live.run.requestID] = stopEpoch
            scheduler.enqueueFrontWithoutScheduling(.init(id: live.run.requestID, request: live.run.turn.request, scope: live.run.scope,
                                                           isResume: true, turnID: live.run.turn.id))
        }
    }

    /// Continue starts without pictures (review 2 of the finished picture, finding H): a look's pictures that waited for the
    /// next request may show a project the creator changed while the turn was paused, so they are dropped and each such
    /// look's result says it wasn't shown.
    private func dropWaitingPictures(_ live: LiveRun) {
        for index in live.run.waitingLooks where live.run.results.indices.contains(index) {
            guard case .object(var entry) = live.run.results[index], case .object(var result)? = entry["result"] else { continue }
            result["notShown"] = .string(Self.notShownAfterContinue)
            entry["result"] = .object(result)
            live.run.results[index] = .object(entry)
        }
        live.run.images = []
        live.run.waitingLooks = []
    }

    /// Continue (#112): resumes the turn that ran out of steps or was blocked mid-run, found by its ID wherever it is in the
    /// thread (#114 Z13). A question ended its turn, so there is nothing to continue after one.
    public func resume() async {
        let runs = resumableRuns.filter(continueCovers)
        guard !isRunning, !runs.isEmpty else { return }
        if approvalNeeded != nil {
            // Nothing starts while the thread needs spending approval: the banner stays and every turn stays resumable.
            refreshStatusAndNotify()
            return
        }
        if let refusal = admitBinding() {
            // The agent the creator now has can't start: every turn stays resumable and the reason shows.
            lastTerminalStatus = .unavailable(.unavailable(reason: refusal))
            refreshStatusAndNotify()
            return
        }
        resumableRuns.removeAll()
        var valid: [LiveRun] = []
        for live in runs {
            approvalStoppedRuns.removeAll { $0.run.turn.id == live.run.turn.id }
            guard let current = project.agentThread?.turns.first(where: { $0.id == live.run.turn.id }) else {
                // Its row left the history: the Resume is stale, and nothing is saved or put back.
                refuse(live.run.turn.request, reason: Self.staleResumeReason)
                continue
            }
            live.run.turn = current
            dropWaitingPictures(live)
            syncResumeScope(live)
            valid.append(live)
        }
        // Front insertion in reverse leaves the original order at the head of the queue, as an approval's resume does.
        for live in valid.reversed() {
            resumingRuns[live.run.requestID] = live
            entryEpochs[live.run.requestID] = stopEpoch
            scheduler.enqueueFrontWithoutScheduling(.init(id: live.run.requestID, request: live.run.turn.request, scope: live.run.scope,
                                                           isResume: true, turnID: live.run.turn.id))
        }
        let started = scheduleReleased()
        launch(started)
        refreshStatusAndNotify()
        if valid.isEmpty || started.isEmpty { finishIdleIfNeeded() }
        for entry in started {
            await waitForEntry(requestID: entry.id, scope: entry.scope)
        }
    }

    public func waitUntilIdle() async {
        guard isRunning else { return }
        await withCheckedContinuation { continuation in
            if !isRunning { continuation.resume() }
            else { idleWaiters.append(continuation) }
        }
    }

    private func isEntryRunning(_ requestID: String) -> Bool {
        preflightingIDs.contains(requestID) || activeRuns[requestID] != nil
    }

    private func isScopeRunning(_ scope: AgentChatScope, requestID: String) -> Bool {
        if isEntryRunning(requestID) { return true }
        if !scheduler.holdsPromotion, scheduler.queued.contains(where: { $0.id == requestID }) { return true }
        return scheduler.running.contains { $0.scope == scope }
    }

    private func stopEntry(id: String) {
        if preflightingIDs.contains(id) {
            preflightStoppingIDs.insert(id)
            preflightTasks[id]?.cancel()
            refreshStatusAndNotify()
            return
        }
        if let live = activeRuns[id] {
            live.stopping = true
            live.activeHarness?.stop()
            live.harnessTask?.cancel()
            live.task?.cancel()
            cancelScopeWaits(requestID: id)
            refreshStatusAndNotify()
        }
    }

    /// The caller's own cancellation (#114 A6, r22 B4): a request still waiting in the queue, one that passed its check and
    /// yielded included, leaves with its saved row and comes back in the quote once; one checking or running stops.
    private func cancelForCaller(id requestID: String) {
        if pendingRequests[requestID] != nil, scheduler.queued.contains(where: { $0.id == requestID }) {
            let cancelled = pendingRequests[requestID]
            if removeQueued(id: requestID), let cancelled {
                refuse(cancelled.request, reason: Self.stoppedBeforeSentReason, sourceTurnID: cancelled.turnID)
                refreshStatusAndNotify()
            }
            return
        }
        callerCancelledIDs.insert(requestID)
        stopHeldIDs.remove(requestID)
        stopEntry(id: requestID)
    }

    private func waitForEntry(requestID: String, scope: AgentChatScope) async {
        if Task.isCancelled {
            cancelForCaller(id: requestID)
        }
        let shouldWait = Task.isCancelled ? isEntryRunning(requestID) : isScopeRunning(scope, requestID: requestID)
        guard shouldWait else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiter = EntryWaiter(requestID: requestID, scope: scope, continuation: continuation)
                if Task.isCancelled { waiter.cancelled = true }
                let stillWaiting = waiter.cancelled ? isEntryRunning(requestID) : isScopeRunning(scope, requestID: requestID)
                if !stillWaiting { continuation.resume() }
                else { entryWaiters.append(waiter) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                for waiter in self.entryWaiters where waiter.requestID == requestID {
                    waiter.cancelled = true
                }
                self.cancelForCaller(id: requestID)
                self.finishIdleIfNeeded()
            }
        }
    }

    /// Promotes the queue after any running scope has been freed or claimed, so a turn waiting to move takes its clip
    /// before a queued request can (#145).
    private func scheduleReleased() -> [AgentChatScheduler.Entry] {
        let claimed = claimScopeWaiters()
        let started = scheduler.schedule()
        for waiter in claimed { waiter.resume(true) }
        return started
    }

    private func stopReleased(_ id: String) -> [AgentChatScheduler.Entry] {
        scheduler.stopWithoutScheduling(id: id)
        return scheduleReleased()
    }

    /// Moves every waiter whose target is free. A move frees the place the turn leaves, so the scan starts over after each one:
    /// a turn passed earlier may be waiting for that place. Continuations resume after the queue is promoted, so a woken turn
    /// does not promote again.
    private func claimScopeWaiters() -> [ScopeWaiter] {
        var claimed: [ScopeWaiter] = []
        var index = 0
        while index < scopeWaiters.count {
            let waiter = scopeWaiters[index]
            guard scheduler.moveRunning(to: waiter.target) else {
                index += 1
                continue
            }
            if let live = activeRuns[waiter.requestID] { live.run.scope = waiter.target.scope }
            scopeWaiters.remove(at: index)
            claimed.append(waiter)
            index = 0
        }
        return claimed
    }

    private func cancelScopeWaits(requestID: String? = nil) {
        let matching = scopeWaiters.filter { requestID == nil || $0.requestID == requestID }
        scopeWaiters.removeAll { requestID == nil || $0.requestID == requestID }
        for waiter in matching { waiter.resume(false) }
    }

    /// True when some running entry that blocks `target` is itself waiting, directly or through another turn, on a place that
    /// overlaps `current`, where the mover is now.
    private func scopeMoveCycles(from current: AgentChatScheduler.Entry, to target: AgentChatScheduler.Entry) -> Bool {
        var seen: Set<String> = [current.id]
        var pending = scheduler.running.filter { $0.id != current.id && $0.overlaps(target) }.map(\.id)
        var index = 0
        while index < pending.count {
            let id = pending[index]
            index += 1
            guard seen.insert(id).inserted, let waiting = scopeWaiters.first(where: { $0.requestID == id }) else { continue }
            if waiting.target.overlaps(current) { return true }
            pending.append(contentsOf: scheduler.running.filter { $0.id != id && $0.overlaps(waiting.target) }.map(\.id))
        }
        return false
    }

    private enum ScopeClaim { case immediate, woken, cancelled }
    private enum SteeredStep { case build(applySteers: Bool), finishTurn, stopped }

    /// After a step takes its steers: move the running entry onto the new scope, wait when another turn holds it, or stay
    /// put when waiting would deadlock (#145). A steer that stays put is deferred, and no later one moves the turn past it.
    private func adoptSteeredScope(_ live: LiveRun, continuedForSteering: Bool) async -> SteeredStep {
        let before = scheduler.running.first { $0.id == live.run.requestID } ?? .init(id: live.run.requestID, scope: live.run.scope)
        // A steer onto another turn's change moves the turn even on its own clip: it waits for the turn that made the change.
        var target = before
        target.scope = AgentChatScope.resolve(request: live.run.turn.request, in: project, defaultClipID: openClipID)
        target.sourceTurnID = AgentChatScheduler.Entry.source(of: live.run.turn.request)
        guard target != before else { return .build(applySteers: true) }
        if !live.deferred.isEmpty || scopeMoveCycles(from: before, to: target) {
            live.committed.restore(&live.run)
            live.deferred += live.undispatched
            live.undispatched.removeAll()
            return continuedForSteering ? .finishTurn : .build(applySteers: false)
        }
        if scheduler.moveRunning(to: target) {
            live.run.scope = target.scope
            launch(scheduleReleased())
            return .build(applySteers: true)
        }
        let claim = await waitForSteeredScope(live, target: target)
        guard claim != .cancelled, !live.stopping, !Task.isCancelled else {
            live.committed.restore(&live.run)
            return .stopped
        }
        if claim == .immediate { launch(scheduleReleased()) }
        return .build(applySteers: true)
    }

    private func waitForSteeredScope(_ live: LiveRun, target: AgentChatScheduler.Entry) async -> ScopeClaim {
        if live.stopping || Task.isCancelled { return .cancelled }
        if scheduler.moveRunning(to: target) {
            live.run.scope = target.scope
            return .immediate
        }
        var claimedImmediately = false
        let claimed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            if live.stopping || Task.isCancelled {
                continuation.resume(returning: false)
                return
            }
            if scheduler.moveRunning(to: target) {
                live.run.scope = target.scope
                claimedImmediately = true
                continuation.resume(returning: true)
                return
            }
            scopeWaiters.append(ScopeWaiter(target: target, continuation: continuation))
        }
        guard claimed, !live.stopping, !Task.isCancelled else { return .cancelled }
        return claimedImmediately ? .immediate : .woken
    }

    /// Continue reads the saved row's aim, including an Undo while the turn was stopped, and the scheduler entry uses that scope.
    private func syncResumeScope(_ live: LiveRun) {
        let scope = AgentChatScope.resolve(request: live.run.turn.request, in: project, defaultClipID: openClipID)
        live.run.scope = scope
        live.committed = Committed(live.run, scope: scope)
    }

    private func steeringTarget(for scope: AgentChatScope) -> LiveRun? {
        // The run working on that clip now, as its Working row says (its committed scope, r21 A7), then the run admitted
        // there, then the latest run.
        for entry in scheduler.running {
            if let live = activeRuns[entry.id], !live.stopping, live.committed.scope == scope { return live }
        }
        for entry in scheduler.running {
            if let live = activeRuns[entry.id], !live.stopping, live.run.scope == scope { return live }
        }
        for entry in scheduler.running.reversed() {
            if let live = activeRuns[entry.id], !live.stopping { return live }
        }
        return nil
    }

    private var primaryLiveRun: LiveRun? {
        for entry in scheduler.running {
            if let live = activeRuns[entry.id] { return live }
        }
        return nil
    }

    /// The one gate (#112). Invariant: once the composer's Stop or close() has moved `stopEpoch` on, nothing authorized
    /// before it starts, is admitted, reaches the connector, opens a question, is recorded for approval or becomes a new
    /// request; and a run stopped on its own row (or by its caller's cancellation) does none of these either. It is asked
    /// at exactly these points, each after any save or notification there has returned:
    /// - `launch`, for every promotion (a follower's own epoch, never the finishing run's flag);
    /// - `runEntry`, after the check and before admission;
    /// - `sendWithThoughts`, right before the connector;
    /// - the finalizer, before it opens the turn's question, records an approval stop, or turns each steer into a request.
    /// Continue's resumable record isn't gated: Continue is the creator's own later action. Every notifying save happens
    /// after its owner's transition (notify last), so a Stop from inside one finds the work where the gate sees it.
    private func passesGate(_ epoch: UInt64?, live: LiveRun? = nil) -> Bool {
        epoch == stopEpoch && live?.stopping != true
    }

    func isStopped(_ run: Run) -> Bool {
        if let live = activeRuns[run.requestID] { return live.stopping }
        return false
    }

    /// The next `q<N>` request id that is not already a scheduler key. A queued row loaded from a file uses its turn id as
    /// its key, and a hand-edited row can be named `q1` (KK9).
    private func allocateRequestID() -> String {
        var id = ""
        repeat {
            nextRequestOrdinal += 1
            id = "q\(nextRequestOrdinal)"
        } while pendingRequests[id] != nil || scheduler.holds(id) || activeRuns[id] != nil || resumingRuns[id] != nil
        return id
    }

    private func allocateTurnID() -> String {
        let turns = project.agentThread?.turns ?? []
        let existingMax = turns.compactMap { AgentTurnIDs.ordinal(of: $0.id) }.max() ?? 0
        nextTurnOrdinal = max(nextTurnOrdinal, existingMax) + 1
        let taken = Set(turns.map(\.id))
        var id = turnIDs.make(nextTurnOrdinal)
        while taken.contains(id) {
            nextTurnOrdinal += 1
            id = turnIDs.make(nextTurnOrdinal)
        }
        return id
    }

    private func launch(_ entries: [AgentChatScheduler.Entry]) {
        var settled: [AgentChatScheduler.Entry] = []
        for entry in entries where scheduler.running.contains(where: { $0.id == entry.id }) {
            // A caller cancellation wins over Stop (EE5): the request is quoted, never held behind Run on.
            if callerCancelledIDs.remove(entry.id) != nil {
                settled += settleGated(entry.id, byStop: false)
                continue
            }
            // The gate's first point (#112): a promotion authorized before the last Stop never starts. It settles instead.
            guard passesGate(entryEpochs[entry.id]) else {
                settled += settleGated(entry.id, byStop: true)
                continue
            }
            // Nothing starts while the chat can't write its project (r25 E1): the request waits behind Run on with its row,
            // and a Continue keeps its checkpoint.
            if writeReason?() != nil {
                holdUnwritable(entry)
                continue
            }
            preflightingIDs.insert(entry.id)
            let task: Task<Void, Never> = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runEntry(entry)
            }
            preflightTasks[entry.id] = task
            if let existing = resumingRuns[entry.id] { existing.task = task }
        }
        if !settled.isEmpty { launch(settled) }
    }

    /// A promotion the chat can't start because it can't write its project (r25 E1): back at its place behind Run on, saved
    /// as a waiting row; a Continue goes back to the run's Continue.
    private func holdUnwritable(_ entry: AgentChatScheduler.Entry) {
        if let resuming = resumingRuns.removeValue(forKey: entry.id) {
            resuming.heldForWrite = true
            if scheduler.queued.contains(where: { !$0.isResume }) { awaitingResume = true }
            launch(releaseSlot(entry.id))
            recordResumable(resuming)
            return
        }
        scheduler.requeueFront(id: entry.id)
        awaitingResume = true
        guard let pending = pendingRequests[entry.id], !persistQueuedRequest(entry.id) else { return }
        _ = scheduler.removeQueuedWithoutScheduling(id: entry.id)
        removePendingRequest(forKey: entry.id)
        refuse(pending.request, reason: Self.chatFullReason, sourceTurnID: pending.turnID)
        endHoldIfNoVisibleRows()
    }

    /// A request admitted, then stopped before it went out because the chat couldn't write its project (r25 E1): it waits
    /// again at its place behind Run on, with its row, rather than in the quote.
    private func holdUnsent(_ request: AgentTurn.Request, from live: LiveRun) {
        let id = live.run.requestID
        // Its row never ended: it never went out, so it waits again, under its own ID (r25 E7), instead of a running row.
        let turnID = live.run.turn.id
        unsentTurnIDs.remove(turnID)
        savedAims[turnID] = nil
        let existing = project.agentThread?.turns.first(where: { $0.id == turnID })
        let preservedCreatedAt = existing?.createdAt ?? live.run.turn.createdAt
        let preservedOffers = existing?.offers.isEmpty == false ? existing!.offers : live.run.turn.offers
        let savedEvents = existing?.events ?? []
        let preservedEvents = savedEvents + AgentTurns.unfiled(live.run.turn.events, in: savedEvents)
        pendingRequests[id] = .init(request: request, turnID: turnID, answers: live.unsentAnswers, steer: live.unsentSteer,
                                    clock: live.run.clock)
        let beforeRemove = project
        let beforeRevision = projectRevision
        if var thread = project.agentThread, thread.turns.contains(where: { $0.id == turnID && $0.state != .queued }) {
            thread.turns.removeAll { $0.id == turnID }
            project.agentThread = thread
        }
        let scope = AgentChatScope.resolve(request: request, in: project, defaultClipID: openClipID)
        scheduler.enqueueWithoutScheduling(.init(id: id, request: request, scope: scope), order: request.acceptance)
        awaitingResume = true
        guard !persistQueuedRequest(id, createdAt: preservedCreatedAt, events: preservedEvents, offers: preservedOffers) else { return }
        // A full chat must not drop a receipt that lived on the admitted row.
        project = beforeRemove
        projectRevision = beforeRevision
        _ = scheduler.removeQueuedWithoutScheduling(id: id)
        removePendingRequest(forKey: id)
        refuse(request, reason: Self.chatFullReason, sourceTurnID: live.run.turn.id)
        endHoldIfNoVisibleRows()
    }

    /// Whether a request that passed its check must wait for an earlier-accepted request now waiting that overlaps it (r21 A1).
    private func yieldsToEarlier(_ entry: AgentChatScheduler.Entry) -> Bool {
        guard let mine = pendingRequests[entry.id]?.request.acceptance else { return false }
        return scheduler.queued.contains { other in
            !other.isResume && other.overlaps(entry)
                && (pendingRequests[other.id]?.request.acceptance).map { $0 < mine } == true
        }
    }

    private func runEntry(_ entry: AgentChatScheduler.Entry) async {
        let blocker = heldBlocker(await preflight())
        let callerCancelled = callerCancelledIDs.remove(entry.id) != nil
        let wasStopping = preflightStoppingIDs.remove(entry.id) != nil
        let heldByStop = stopHeldIDs.remove(entry.id) != nil
        preflightingIDs.remove(entry.id)
        let runningTask = preflightTasks.removeValue(forKey: entry.id)

        // The gate's second point (#112): after the check and before admission. Stop, the caller's cancellation, or a Stop
        // that came after the action that authorized it settle the entry in the one settle. The caller's cancellation wins
        // over Stop (EE5): the request is quoted, never held behind Run on.
        if callerCancelled || wasStopping || Task.isCancelled || !passesGate(entryEpochs[entry.id]) {
            let byStop = !callerCancelled && (heldByStop || entryEpochs[entry.id] != stopEpoch)
            let nextEntries = settleGated(entry.id, byStop: byStop)
            clearApprovalIfIdle()
            setPreflightStatus(.stopped)
            if !nextEntries.isEmpty {
                launch(nextEntries)
                refreshStatusAndNotify()
            }
            finishIdleIfNeeded()
            return
        }

        if let blocker {
            var nextEntries: [AgentChatScheduler.Entry] = []
            var shown: Status? = blocker
            if case .approvalRequired(let approval) = blocker {
                // The thread needs spending approval: nothing new starts until Allow (#112).
                awaitApproval(approval)
                shown = nil
                if let resuming = resumingRuns.removeValue(forKey: entry.id) {
                    // A Resume stays stopped and resumable, as main does, and Allow resumes it.
                    scheduler.stopWithoutScheduling(id: entry.id)
                    approvalStoppedRuns.append(resuming)
                    recordResumable(resuming)
                } else {
                    scheduler.requeueFront(id: entry.id)
                    if !persistQueuedRequest(entry.id) {
                        // The chat can't hold it while it waits; drop it rather than keep it only in memory, and refuse it
                        // on its own line so another turn's status can't hide the reason.
                        _ = scheduler.removeQueuedWithoutScheduling(id: entry.id)
                        if let dropped = removePendingRequest(forKey: entry.id) { refuse(dropped.request, reason: Self.chatFullReason, sourceTurnID: dropped.turnID) }
                    }
                }
                clearApprovalIfIdle()
                nextEntries = scheduleReleased()
            } else {
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = stopReleased(entry.id)
                } else {
                    scheduler.stopWithoutScheduling(id: entry.id)
                }
                if let pending = removePendingRequest(forKey: entry.id) {
                    // A request whose check failed comes back in the quote, never consumed (#112).
                    refuse(pending.request, reason: Self.checkFailedReason, sourceTurnID: pending.turnID)
                    if let turnID = pending.turnID { removePersistedQueuedTurn(turnID) }
                }
                if let resuming = resumingRuns.removeValue(forKey: entry.id) {
                    // A Resume whose check failed stays stopped where it was; Resume tries it again.
                    recordResumable(resuming)
                }
                clearApprovalIfIdle()
            }
            if let shown { setPreflightStatus(shown) } else { refreshStatusAndNotify() }
            if !nextEntries.isEmpty {
                launch(nextEntries)
                refreshStatusAndNotify()
            }
            finishIdleIfNeeded()
            return
        }

        // On each scope, requests start in the order they were accepted (r21 A1): a checked request yields to an
        // earlier-accepted one now waiting on an overlapping scope, such as a steer converted while this check was out. It
        // goes back to its own place with its ID, number and authorization, and the earlier one starts first. Nothing
        // admitted is ever moved.
        if resumingRuns[entry.id] == nil, yieldsToEarlier(entry) {
            scheduler.requeueFront(id: entry.id)
            // It is saved as it goes back (r22 B1): a request that started its check at once had no saved row, and one the
            // chat can't hold comes back with the chat-full reason rather than waiting in memory only.
            if !persistQueuedRequest(entry.id) {
                _ = scheduler.removeQueuedWithoutScheduling(id: entry.id)
                if let dropped = removePendingRequest(forKey: entry.id) {
                    refuse(dropped.request, reason: Self.chatFullReason, sourceTurnID: dropped.turnID)
                }
            }
            let nextEntries = scheduleReleased()
            refreshStatusAndNotify()
            if !nextEntries.isEmpty {
                launch(nextEntries)
                refreshStatusAndNotify()
            }
            finishIdleIfNeeded()
            return
        }

        let live: LiveRun
        if let resuming = resumingRuns.removeValue(forKey: entry.id) {
            guard let thread = project.agentThread,
                  let index = thread.turns.firstIndex(where: { $0.id == resuming.run.turn.id }) else {
                // Its row left the history before the Resume could start: refuse the stale Resume. Nothing is saved, so no
                // old row or bought event comes back.
                let nextEntries: [AgentChatScheduler.Entry]
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = stopReleased(entry.id)
                } else {
                    scheduler.stopWithoutScheduling(id: entry.id)
                    nextEntries = []
                }
                refuse(resuming.run.turn.request, reason: Self.staleResumeReason)
                refreshStatusAndNotify()
                if !nextEntries.isEmpty {
                    launch(nextEntries)
                    refreshStatusAndNotify()
                }
                finishIdleIfNeeded()
                return
            }
            var stamped = thread.turns[index]
            stamped.state = .running
            // A resume on another agent names it on its row as it goes out (#112).
            stamped.connector = connector.id.rawValue
            stamped.model = model
            // The stamp goes through the same bounded save as a fresh turn, with the row pinned: a row the chat can't hold
            // is refused and handed back before anything is sent, and its last valid checkpoint stays.
            resumingRuns[entry.id] = resuming
            let admission = admitResume(stamped, resuming: resuming)
            resumingRuns.removeValue(forKey: entry.id)
            if admission == .held {
                let nextEntries: [AgentChatScheduler.Entry]
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = stopReleased(entry.id)
                } else {
                    scheduler.stopWithoutScheduling(id: entry.id)
                    nextEntries = []
                }
                refreshStatusAndNotify()
                if !nextEntries.isEmpty {
                    launch(nextEntries)
                    refreshStatusAndNotify()
                }
                finishIdleIfNeeded()
                return
            }
            guard admission == .admitted, let saved = project.agentThread?.turns.first(where: { $0.id == stamped.id }) else {
                let nextEntries: [AgentChatScheduler.Entry]
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = stopReleased(entry.id)
                } else {
                    scheduler.stopWithoutScheduling(id: entry.id)
                    nextEntries = []
                }
                // A Continue hands back the request it resumed, and the steers it caught.
                refuse(resuming.run.turn.request, reason: Self.chatFullReason)
                for steer in resuming.pendingSteering { refuseSteer(steer.request, from: resuming, reason: Self.chatFullReason) }
                resuming.pendingSteering.removeAll()
                refreshStatusAndNotify()
                if !nextEntries.isEmpty {
                    launch(nextEntries)
                    refreshStatusAndNotify()
                }
                finishIdleIfNeeded()
                return
            }
            resuming.stopping = false
            resuming.run.turn = saved
            savedAims[saved.id] = SavedAim(aim: saved.request.aim)
            // The resumed request is what its row says: a row whose aim changed since the run ended (an Undo) takes its range
            // and aimed change from that aim, as a fresh admission does (r20 Z2).
            if saved.request.aim != resuming.committed.aim {
                resuming.run.range = AgentAimBounds.resolveRange(saved.request.aim, project: project)
                resuming.run.aimedChange = Self.aimedChange(saved.request.aim, in: project)
            }
            resuming.committed = Committed(resuming.run, scope: saved.request.aim == nil ? nil
                : AgentChatScope.resolve(request: saved.request, in: project, defaultClipID: openClipID))
            resuming.resumed = true
            resuming.sentSinceAdmission = false
            // A new admission starts clean: a write hold from the previous Continue must not make a later Stop look like
            // another held resume (REGRESSIONS3).
            resuming.heldForWrite = false
            live = resuming
        } else if let pending = removePendingRequest(forKey: entry.id) {
            let turnID = pending.turnID ?? allocateTurnID()
            let prior = pending.turnID.flatMap { id in project.agentThread?.turns.first(where: { $0.id == id }) }
            let createdAt = prior?.createdAt ?? now()
            // A queued request re-checks its mark when it goes out, not when it was queued (ADR-R48).
            let checked = outgoing(pending.request)
            let request = checked.request
            // The admitted row keeps the queued row's receipt and offer. A save keeps only the offers the turn names.
            let turn = AgentTurn(id: turnID, createdAt: createdAt, request: request,
                                 connector: connector.id.rawValue, model: model,
                                 offers: prior?.offers ?? [], events: prior?.events ?? [])
            // An answer carries its question only while the question is open, read from the project before the running row
            // is saved, and never closed by the answer's own row (#114 round 8, XM4).
            let question = pending.answers.flatMap { asked in
                openQuestions(ignoring: turnID).contains { $0.turn == asked.turn } ? asked.question.text : nil
            }
            // The running row is recorded without notifying; the chat hears of it once the run is its owner (#112). Admission
            // is the first of the row aim's two writers: the request's own aim (r19 W1).
            savedAims[turn.id] = SavedAim(aim: turn.request.aim)
            if !admit(turn) {
                savedAims[turn.id] = nil
                // The chat can't save the running row: refuse the request into the quote before anything is sent, even
                // with a free slot. A saved queued row goes with it, so nothing on disk waits for an entry the scheduler no
                // longer has, and no request is both quoted and saved.
                refuse(pending.request, reason: Self.chatFullReason, sourceTurnID: pending.turnID)
                if let queuedID = pending.turnID { removePersistedQueuedTurn(queuedID) }
                let nextEntries = releaseSlot(entry.id)
                launch(nextEntries)
                refreshStatusAndNotify()
                finishIdleIfNeeded()
                return
            }
            var run = Run(requestID: entry.id, scope: entry.scope, turn: turn,
                          range: AgentAimBounds.resolveRange(request.aim, project: project))
            run.question = question
            run.answers = question == nil ? nil : pending.answers?.turn
            run.clock = pending.clock
            // A steer that waited keeps the row it took when it was accepted (#114 V3).
            run.aimedChange = pending.steer.map(\.row) ?? Self.aimedChange(request.aim, in: project)
            run.ownAim = pending.request.aim?.kind == .mark ? request.aim : nil
            live = LiveRun(run: run, startedAt: now())
            // Said when the run's first request goes out, and not at all if it never does (#114 H4, I4).
            if let cut = checked.cut { live.provisional.append { [weak self] in self?.onMarkCut?(cut) } }
            live.task = runningTask
            if let admitted = project.agentThread?.turns.first(where: { $0.id == turn.id }) {
                live.run.turn = admitted
            }
            live.unsentRequest = pending.request
            live.unsentAnswers = pending.answers
            live.unsentSteer = pending.steer
            live.unsentSourceTurnID = pending.turnID
            unsentTurnIDs.insert(turn.id)
        } else {
            let nextEntries: [AgentChatScheduler.Entry]
            if approvalNeeded == nil && !awaitingResume {
                nextEntries = stopReleased(entry.id)
            } else {
                scheduler.stopWithoutScheduling(id: entry.id)
                nextEntries = []
            }
            if !nextEntries.isEmpty {
                launch(nextEntries)
                refreshStatusAndNotify()
            }
            finishIdleIfNeeded()
            return
        }

        // A run carries its entry's epoch; an entry with none never passes the gate.
        live.epoch = entryEpochs.removeValue(forKey: entry.id) ?? .max
        activeRuns[entry.id] = live
        scheduler.setTurn(id: entry.id, turnID: live.run.turn.id)
        // Notify last (#112): the admission is announced only now that the run owns it, so a Stop from this notification
        // marks it stopping and the send gate keeps it from the connector.
        onChange?()
        await execute(live)
    }

    private func execute(_ live: LiveRun) async {
        let harness = (connector.id == .claudeCode || connector.id == .codex) && connector is CLIConnector
        let harnessName = connector.id == .codex ? "Codex" : "Claude Code"
        let started = ContinuousClock.now
        var usage: [LLMUsage?] = []
        lastRequestMetrics = nil
        var outcome: Status = .stopped
        // The question the turn ended with (#114): its steers are quoted, never sent on.
        var asked: Question? = nil
        var resumable = false
        var waitsForApproval = false
        // A check between steps that failed (r17 R2): the turn ended before it took its steers.
        var checkFailed = false
        var toolDiscoveryFailed = false
        var chatFullAtGate = false
        var saveFailed = false

        defer {
            func total(_ key: KeyPath<LLMUsage, Int?>, missingAsZero: Bool = false) -> Int? {
                // A plain loop: hosted Xcode 26 rejects a closure capturing the key path as a data race.
                guard !usage.isEmpty else { return nil }
                var sum = 0
                for item in usage {
                    guard let item, let value = item[keyPath: key] ?? (missingAsZero ? 0 : nil) else { return nil }
                    sum += value
                }
                return sum
            }
            lastRequestMetrics = .init(loop: harness ? "session" : "step", elapsedMS: Int(aiDurationSeconds(started.duration(to: .now)) * 1000),
                                       replies: usage.count, inputTokens: total(\.input), outputTokens: total(\.output),
                                       cacheReadTokens: total(\.cacheRead, missingAsZero: true),
                                       cacheWriteTokens: total(\.cacheWrite, missingAsZero: true),
                                       inputIncludesCache: connector.id == .codex)

            activeRuns.removeValue(forKey: live.run.requestID)
            savedAims[live.run.turn.id] = nil
            live.endedAt = now()
            live.activeStep = nil
            live.thoughtSummary = ""
            if activeRuns.isEmpty {
                if toolDiscoveryFailed {
                    lastActivityTurnID = nil; lastActivityStartedAt = nil; lastActivityEndedAt = nil; lastFinishedSteps = []
                } else {
                    lastActivityTurnID = live.run.turn.id
                    lastActivityStartedAt = live.startedAt
                    lastActivityEndedAt = live.endedAt
                    lastFinishedSteps = live.finishedSteps
                }
            }

            // The gate's fourth point (#112), asked after every save and notification above has returned, never from the
            // outcome chosen before them.
            let mayGoOn = passesGate(live.epoch, live: live)
            // Notices about a request that never went out are dropped with it (#114 I4).
            live.provisional.removeAll()
            if asked != nil && !mayGoOn {
                // Stop landed while the question was being saved: it never opens (#112), and its steers come back as stopped.
                questions.removeValue(forKey: TurnKey(live.run.turn))
                asked = nil
                outcome = .stopped
            }
            do {
                // What the run sends next, if it is continued, is what its row says (r20 Z2).
                live.committed.restore(&live.run)
                live.stagedSteering.removeAll()
                if resumable && !saveFailed {
                    // Allow never revives a turn stopped after the authorizing action; Continue stays the creator's.
                    if waitsForApproval && mayGoOn { approvalStoppedRuns.append(live) }
                    var failed = false
                    if case .failed = outcome { failed = true } else if case .modelUnavailable = outcome { failed = true }
                    recordResumable(live, failed: failed)
                }
                // In the order they were accepted: those the cycle guard deferred, those taken for the next request, then
                // those still waiting.
                let undelivered = live.deferred + live.undispatched + live.pendingSteering
                live.deferred.removeAll()
                live.undispatched.removeAll()
                live.pendingSteering.removeAll()
                // The finishing run leaves the scheduler before any steer's save can notify (#112).
                scheduler.stopWithoutScheduling(id: live.run.requestID)
                var droppedSteering: [AgentTurn.Request] = []
                if asked != nil {
                    // A turn that ends with a question sends none of its steers on: the question comes first (#114 I6).
                    // Requests the creator queued stay and go out in order.
                    for steer in undelivered { refuseSteer(steer.request, from: live, reason: Self.askedFirstReason) }
                } else if outcome == .stopped || !mayGoOn {
                    // A stop hands back every steer and answer it caught before they went out, in the quote (#112), even
                    // when it landed after the turn finished: nothing goes to the agent after Stop. A fresh request stopped
                    // before it ever reached the connector comes back too: its row ends stopped and empty.
                    if let unsent = live.unsentRequest {
                        if live.heldForWrite { holdUnsent(unsent, from: live) }
                        else { refuse(unsent, reason: Self.stoppedBeforeSentReason, sourceTurnID: live.unsentSourceTurnID) }
                    }
                    live.unsentRequest = nil
                    live.unsentAnswers = nil
                    live.unsentSteer = nil
                    live.unsentSourceTurnID = nil
                    for steer in undelivered { refuseSteer(steer.request, from: live, reason: Self.stoppedBeforeSentReason) }
                } else if chatFullAtGate {
                    // Refused at its first gate, the request itself never went out: it comes back in the quote too, with
                    // its saved row and its steers (r21 A2).
                    if let unsent = live.unsentRequest {
                        // It names the row it came from, the one kept with its admitted aim, even when it started at once
                        // and had no queued row (r22 DD6).
                        refuse(unsent, reason: Self.chatFullReason, sourceTurnID: live.unsentSourceTurnID ?? live.run.turn.id)
                    }
                    live.unsentRequest = nil
                    live.unsentAnswers = nil
                    live.unsentSteer = nil
                    live.unsentSourceTurnID = nil
                    for steer in undelivered { refuseSteer(steer.request, from: live, reason: Self.chatFullReason) }
                } else if checkFailed {
                    // A failed check between steps ends the turn before it took its steers: they were meant for this turn,
                    // so they come back in the quote with the check's reason, never as requests of their own (r17 R2, as
                    // main's dropsUnsent). Queued work and a key hold's steers, which wait for Allow, are untouched.
                    for steer in undelivered { refuseSteer(steer.request, from: live, reason: Self.checkFailedReason) }
                } else {
                    // A converted steer keeps its steer's acceptance number and waits at that place among every waiting
                    // request, whichever run finished first (r20 Z3).
                    for (index, steer) in undelivered.enumerated() {
                        // The gate before each steer: a Stop from the previous steer's save sends the rest to the quote, and
                        // the steers already saved stay held rows behind Run on.
                        guard passesGate(live.epoch, live: live) else {
                            for rest in undelivered[index...] { refuseSteer(rest.request, from: live, reason: Self.stoppedBeforeSentReason) }
                            break
                        }
                        var stamped = steer.request
                        stamped.aim = stamped.aim ?? live.run.turn.request.aim ?? .clip(openClipID)
                        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)
                        let reqID = allocateRequestID()
                        // It keeps the row it aimed at when it was accepted (#114 V3), for as long as the session holds it.
                        pendingRequests[reqID] = .init(request: stamped, turnID: nil, steer: steer)
                        // A steer turned into a request inherits its run's epoch.
                        entryEpochs[reqID] = live.epoch
                        scheduler.enqueueWithoutScheduling(.init(id: reqID, request: stamped, scope: scope), order: stamped.acceptance)
                        if !persistQueuedRequest(reqID) {
                            _ = scheduler.removeQueuedWithoutScheduling(id: reqID)
                            removePendingRequest(forKey: reqID)
                            entryEpochs.removeValue(forKey: reqID)
                            droppedSteering.append(steer.request)
                        }
                    }
                }
                // Steering the chat can't hold is refused on its own line, not in this turn's status.
                for req in droppedSteering { refuseSteer(req, from: live, reason: Self.chatFullReason) }
                // A turn its check stopped for spending approval shows as stopped; the banner asks for the approval.
                lastTerminalStatus = waitsForApproval ? .stopped : outcome
                let nextEntries = scheduleReleased()
                // Notify terminal state before starting the next turn so sequential announcements fire cleanly. Each
                // follower passes the gate at launch.
                refreshStatusAndNotify()
                if !nextEntries.isEmpty && approvalNeeded == nil {
                    launch(nextEntries)
                    refreshStatusAndNotify()
                }
            }
            finishIdleIfNeeded()
        }

        if live.run.sentMarks.isEmpty, live.run.outgoingMarks.isEmpty, let aim = live.run.turn.request.aim, aim.kind == .mark {
            live.run.outgoingMarks = [aim]
        }
        next = []
        do {
            if !harness { try save(live.run.turn) }
            var index = 0
            var badReply = false
            var recheck = false
            var continuedForSteering = false
            var carriedReply: AgentChatReply?
            while index < stepLimit(live.run) || live.run.feedback != nil && live.run.didMatchRetry {
                let steeringOnly = continuedForSteering
                continuedForSteering = false
                if live.stopping || Task.isCancelled { break }
                // A directing run past its 45 minutes (the app's checks don't count) gets one more step to answer in.
                if live.run.lastStep == nil, live.run.sceneClock.outOfTime(started: live.startedAt, at: now()) {
                    live.run.lastStep = index + 1
                    live.run.feedback = AgentScenes.outOfTime
                }
                let checked: Status? = index > 0 || recheck ? heldBlocker(await preflight()) : nil
                recheck = false
                // Stop is checked again after the check's await, through the gate: a turn the creator stopped meanwhile ends
                // stopped, nothing more goes out even when the check said ready or asked for a key, and it never waits for
                // approval (#112, #114 Y5, I8).
                if !passesGate(live.epoch, live: live) || Task.isCancelled { break }
                if let blocker = checked {
                    if case .approvalRequired(let approval) = blocker {
                        // The thread needs spending approval: the turn stops at this step boundary, as main stops it, and
                        // Allow resumes it (#112).
                        awaitApproval(approval)
                        waitsForApproval = true
                    } else {
                        checkFailed = true
                    }
                    outcome = blocker
                    resumable = true
                    try finish(live, status: blocker)
                    return
                }
                // A directing run goes on only while the check lists the scene tools; otherwise, resumed on a key or after a
                // send that found one, its next request is an ordinary one (review 5, cause 7).
                if live.run.directing, !sceneTools { live.run.leaveDirecting() }
                // The steers are taken before any of them is said to have lost its mark, so one accepted meanwhile waits for
                // the next request (#114 H4). Only the steers taken here move the run: they aim the request being built, and
                // reach the saved row only when it crosses the connector gate (r19 W1). A pending steer changes nothing.
                let taken = live.pendingSteering
                live.pendingSteering.removeAll()
                live.undispatched += taken
                retarget(&live.run, from: taken)
                let adopted = await adoptSteeredScope(live, continuedForSteering: steeringOnly)
                if case .stopped = adopted { break }
                if case .finishTurn = adopted {
                    guard let reply = carriedReply else { break }
                    let mismatch = AgentChatMatch.missing(in: reply.say, changes: live.run.turn.changes, revised: live.run.claims, projects: [project])
                    next = reply.next
                    guard await finalizeChecks(live, mismatch: mismatch) else { break }
                    if let learn = reply.learn { recordLearning(learn, turn: live.run.turn) }
                    outcome = .finished
                    try finish(live, status: .finished)
                    return
                }
                if case .build(let applySteers) = adopted, applySteers {
                    let steers = taken.map { outgoing($0.request) }
                    live.stagedSteering += steers.map(\.request)
                    live.run.outgoingMarks += steers.compactMap(\.request.aim).filter { $0.kind == .mark }
                    if let cut = steers.lazy.compactMap(\.cut).first { live.provisional.append { [weak self] in self?.onMarkCut?(cut) } }
                }
                let activeStepNum = index + 1
                live.progress = live.run.turn.summary
                live.step = activeStepNum
                refreshStatusAndNotify()
                var expectedProposalInputs = project
                guard !live.stopping, !Task.isCancelled else { break }
                let reply: AgentChatReply
                do {
                    let raw: RawCompletion
                    if harness { raw = try await completeHarness(live) }
                    else {
                        var pictures = await newMarkPictures(live)
                        guard !live.stopping, !Task.isCancelled else { break }
                        // The picture notices are told with the step's first request, and by a retry only when what it
                        // carries changed (#114 PM1, PW2).
                        var told: PictureCounts?
                        raw = try await complete(in: live) {
                            // Everything awaited comes first: the project digest, then the pictures. The marks are checked
                            // against the live project after that, and the request is built from that check with nothing
                            // awaited in between; a picture whose mark was cut leaves its slot to the next mark (#114 K2, K3).
                            let projectDigest = await self.digest(for: live.run)
                            #if DEBUG
                            try await self.preparingRequest?()
                            #endif
                            repeat { await self.fillPictures(&pictures, in: live) }
                            while self.recheckMarks(live, pictures: &pictures) && pictures.hasMore && !live.stopping && !Task.isCancelled
                            // A run stopped or cancelled while its preparation was awaited builds nothing: the chat that
                            // supplies its context may be gone (r23 C4).
                            if live.stopping || Task.isCancelled { throw CancellationError() }
                            let counts = self.notePictures(live, pictures, told: told)
                            var request = self.makeRequest(live.run, digest: projectDigest, steering: live.run.steering + live.stagedSteering)
                            // A marked message's pictures and a look's go together; neither replaces the other.
                            if !pictures.images.isEmpty { request.images = pictures.images.map(\.image) + request.images }
                            // Only a picture that goes out counts as sent; the gate right before the connector decides that.
                            self.markSent(live, pictures)
                            told = counts
                            return request
                        }
                        // The look's pictures went out with this request and its retries; they never go again.
                        live.run.images = []
                        live.run.waitingLooks = []
                    }
                    usage.append(raw.usage)
                    guard !live.stopping, !Task.isCancelled else { break }
                    reply = try AgentChatReply(raw, harness: harness)
                    badReply = false
                } catch is AgentScenes.NeedsPlan {
                    // The connector found a key as it sent the scene tools: the request goes again, after a new check,
                    // without them (review 5, cause 7).
                    guard !live.stopping, !Task.isCancelled else { break }
                    sceneTools = false
                    recheck = true
                    continue
                } catch LLMError.invalidOutput(let reason) {
                    guard !live.stopping, !Task.isCancelled else { break }
                    if harness || badReply { throw LLMError.invalidOutput(reason: reason) }
                    badReply = true
                    live.run.feedback = "Your reply did not match agent_step: \(reason) Reply again using the required schema."
                    continue
                }
                index += 1
                live.run.feedback = nil
                live.run.turn.summary = reply.say
                if !reply.done {
                    live.progress = reply.say
                    live.step = activeStepNum
                    refreshStatusAndNotify()
                }
                for call in reply.calls {
                    if live.stopping || Task.isCancelled { break }
                    beginActivityStep(call, in: live)
                    defer { finishActivityStep(in: live) }
                    var runCopy = live.run
                    let applied: Project?
                    do {
                        applied = try await perform(call, run: &runCopy, expectedProposalInputs: expectedProposalInputs)
                        live.run = runCopy
                    } catch {
                        live.run = runCopy
                        throw error
                    }
                    if let applied {
                        expectedProposalInputs = applied
                    }
                }
                if live.stopping || Task.isCancelled { break }
                // A question ends its turn, finalized like a finished one: its check refreshed if stale and its refusal said.
                // The saved summary holds the question, so the transcript and the next request's history have it (#114 V1,
                // V10). The turn's slot frees, so the clip's next queued request starts. It stays on the clip of the request
                // that asked it: `finish` saves the aim that went out (r17 R6, r18 V2).
                if let question = reply.question, mode != .claude {
                    guard await finalizeChecks(live, refreshOnly: true) else { break }
                    live.run.turn.summary = AgentChatPrompt.questionSummary(say: reply.say, question: question.text)
                    asked = question
                    outcome = .question(question)
                    try finish(live, status: outcome)
                    return
                }
                // Steers accepted while the reply was on its way keep their aim until the next step takes them, after its
                // check: a check that fails quotes them and leaves the row on the aim that went out (r18 V6).
                guard reply.done else {
                    if harness { throw LLMError.invalidOutput(reason: "The \(harnessName) session did not finish its turn.") }
                    continue
                }
                // A look in the same reply as done waits until its pictures were seen: the next request carries them.
                if !harness, !live.run.images.isEmpty, index < stepLimit(live.run) { continue }
                if !harness, !live.pendingSteering.isEmpty, index < stepLimit(live.run) {
                    continuedForSteering = true
                    carriedReply = reply
                    continue
                }
                let mismatch = AgentChatMatch.missing(in: reply.say, changes: live.run.turn.changes, revised: live.run.claims, projects: [project])
                if let mismatch, !harness, !live.run.didMatchRetry {
                    live.run.didMatchRetry = true
                    live.run.feedback = "Your summary mentions \(mismatch), but no \(mismatch) change was made. Fix it or correct the summary."
                    continue
                }
                next = reply.next
                guard await finalizeChecks(live, mismatch: mismatch) else { break }
                if let learn = reply.learn { recordLearning(learn, turn: live.run.turn) }
                outcome = .finished
                try finish(live, status: .finished)
                return
            }
            if live.stopping || Task.isCancelled {
                outcome = .stopped
                resumable = live.heldForWrite && live.resumed && !unsentTurnIDs.contains(live.run.turn.id)
                let rowRunning = project.agentThread?.turns.contains(where: { $0.id == live.run.turn.id && $0.state == .running }) == true
                // A break out of picture preparation never publishes a stopped row for a request that did not go out (KK10).
                if live.heldForWrite && (live.unsentRequest != nil || !rowRunning) { return }
                try finish(live, status: .stopped)
            } else {
                outcome = .budget(stepLimit(live.run))
                resumable = true
                try finish(live, status: outcome)
            }
        } catch is ChatFullAtGate where !live.stopping && !Task.isCancelled {
            // The chat couldn't hold the aim this step would go out with: the step never went, its steers come back with
            // the chat-full reason, and the row keeps the aim it had (r20 Z1).
            chatFullAtGate = true
            outcome = .failed(Self.chatFullReason)
            do { try finish(live, status: outcome) } catch {
                saveFailed = true
                settleUnsaved(live, stopped: false)
            }
        } catch HarnessFailure.toolDiscovery where !live.stopping && !Task.isCancelled {
            toolDiscoveryFailed = true
            outcome = .failed("\(harnessName) couldn't connect to VoxClip's tools. Try again.")
            // Its reservation did nothing, so it goes; a row that holds anything keeps it and fails.
            settleUnsaved(live, stopped: false)
        } catch {
            outcome = live.stopping || Task.isCancelled ? .stopped : failure(error, turn: live.run.turn)
            // A run whose request never reached its connector has nothing to continue (r19 W2): Continue would send it a
            // second time, after its question's card could already answer again (r18 V4).
            // A Continue stopped because the chat couldn't write its project keeps its Continue (r25 E1, JJ6).
            resumable = (outcome != .stopped || live.heldForWrite && live.resumed) && !unsentTurnIDs.contains(live.run.turn.id)
            // A request held because the chat couldn't write its project never went out: its row waits again rather than
            // ending stopped (r25 E1).
            if outcome == .stopped, live.heldForWrite {
                let rowRunning = project.agentThread?.turns.contains(where: { $0.id == live.run.turn.id && $0.state == .running }) == true
                if live.unsentRequest != nil || !rowRunning { return }
            }
            do { try finish(live, status: outcome) }
            catch {
                saveFailed = true
                settleUnsaved(live, stopped: outcome == .stopped)
                outcome = .failed("Couldn't save the chat turn. The project and paid output are intact.")
            }
        }
    }

    /// The end of a turn that finishes or asks a question (#114 V10): the check card is run again when the checked input
    /// changed (or, for a finished turn, when there is none yet), then a claimed change that didn't happen and a refused
    /// change are said on the turn. False when the turn was stopped meanwhile.
    private func finalizeChecks(_ live: LiveRun, mismatch: String? = nil, refreshOnly: Bool = false) async -> Bool {
        // The explicitly checked clip, unless a later step removed it; then this turn's own clip scope, then the open clip.
        let liveIDs = Set(project.edits.clips.map(\.id))
        let checkedClip = (live.run.checkedInput?.clipID).flatMap { liveIDs.contains($0) ? $0 : nil }
        let scopedClip = live.run.scope.clipID.flatMap { liveIDs.contains($0) ? $0 : nil }
        let openClip = [openClipID, project.edits.activeClipId].compactMap { $0 }.first { liveIDs.contains($0) }
        if let clip = checkedClip ?? scopedClip ?? openClip ?? project.edits.clips.first?.id {
            let explicitTargets = live.run.checkedInput?.targets ?? []
            let names = explicitTargets + TimelineCheck.namedPlatforms(in: live.run.turn.request.text)
                .filter { !explicitTargets.contains($0) }
            let input = CheckInput(project: project, clipID: clip, targets: names, turnID: live.run.turn.id)
            let stale = live.run.turn.check != nil && live.run.checkedInput != input
            if stale || !refreshOnly && live.run.turn.check == nil {
                let result = try? await check?(project, clip, names)
                if live.stopping || Task.isCancelled { return false }
                live.run.turn.check = Self.readCheck(result
                    ?? HarnessTools.timelineCheck(project: project, clipID: clip, names: names, shared: shared, projectURL: projectURL))
            }
        } else if !refreshOnly {
            live.run.turn.check = nil
        }
        if let mismatch { appendCheck("Claude said it added \(mismatch), but nothing changed there.", to: &live.run.turn) }
        if let refusal = live.run.refusal { appendCheck("Couldn't make this change: \(refusal)", to: &live.run.turn) }
        return true
    }

    private enum HarnessFailure: Error { case toolDiscovery }

    private final class HarnessState {
        var snapshot: Project
        var closed = false
        init(project: Project) { snapshot = project }
    }

    private func completeHarness(_ live: LiveRun) async throws -> RawCompletion {
        let pictures = await newMarkPictures(live)
        guard !live.stopping, !Task.isCancelled else { throw LLMError.cancelled }
        let state = HarnessState(project: project)
        let projectID = project.id
        let scenes = sceneTools
        let tools = try HarnessTool.mcpDefinitions(shared: shared, scenes: scenes)
        let answer: @MainActor @Sendable (String, JSONValue) async throws -> HarnessResult = { [weak self, weak live] name, args in
            guard let self, let live, !state.closed, !live.stopping, self.project.id == projectID else {
                throw HarnessError.invalid("This chat request is no longer open.")
            }
            let call = AgentChatReply.Call(tool: name, args: args)
            // A directing run past its 40 steps or its 45 minutes finishes with what it proposed (step 4).
            if live.run.directing, live.finishedSteps.count >= AgentScenes.directingSteps { throw HarnessError.invalid(AgentScenes.outOfSteps) }
            if live.run.sceneClock.outOfTime(started: live.startedAt, at: self.now()) { throw HarnessError.invalid(AgentScenes.outOfTime) }
            self.beginActivityStep(call, in: live)
            live.progress = live.run.turn.summary
            live.step = live.finishedSteps.count + 1
            self.refreshStatusAndNotify()
            defer { self.finishActivityStep(in: live) }
            let resultCount = live.run.results.count
            var runCopy = live.run
            let baseline: Project?
            do {
                baseline = try await self.perform(call, run: &runCopy, expectedProposalInputs: state.snapshot, advanceOnRead: true)
                live.run = runCopy
            } catch {
                live.run = runCopy
                throw error
            }
            if let baseline { state.snapshot = baseline }
            guard !state.closed, live.run.results.count > resultCount, let result = live.run.results.last else { throw LLMError.cancelled }
            let output = result[ai: "result"]
            guard result[ai: "ok"].aiBool == true else {
                throw HarnessError.invalid(output[ai: "refusal"].aiString ?? AgentChatPrompt.text(output))
            }
            let images = name == HarnessTool.readFrames.rawValue ? live.run.images.map { HarnessResult.Frame(requested: 0, actual: 0, jpeg: $0.data.base64EncodedString()) } : []
            // A live session gets a look's pictures in that tool's own result, once.
            live.run.images = []
            live.run.waitingLooks = []
            return HarnessResult(output.aiObject ?? [:], images: images)
        }
        let rpc = HarnessRPC(tools: tools, allowed: HarnessTool.allCases,
                             instructions: "Read the open VoxClip project. Only the creator can spend, export, or post.",
                             requireToolDiscovery: true, scenes: scenes ? SceneTool.allCases : [],
                             sceneDispatch: { try await answer($0.rawValue, $1) }) { try await answer($0.rawValue, $1) }
        #if DEBUG
        try await startingToolHost?()
        #endif
        let host = try await HarnessHTTP.start(rpc: rpc, maximumBytes: scenes ? SceneTools.maximumRequestBytes : HarnessInbox.maximumBytes)
        live.activeHarness = host
        defer {
            state.closed = true
            host.stop()
            live.activeHarness = nil
            live.harnessTask = nil
        }
        guard !live.stopping else { throw LLMError.cancelled }
        let task = Task {
            // Everything awaited comes first: the tool host, then the pictures. The marks are checked against the live
            // project after that, and the request and the tools' view of the run come from that check with nothing awaited
            // in between (#114 K2, K3). It is built inside the task that sends it, so an edit queued while the tools host
            // started, or ahead of this task, is in the project it is built from (#112).
            #if DEBUG
            try await self.preparingRequest?()
            #endif
            var current = pictures
            repeat { await self.fillPictures(&current, in: live) }
            while self.recheckMarks(live, pictures: &current) && current.hasMore && !live.stopping && !Task.isCancelled
            // A run stopped or cancelled while its preparation was awaited builds nothing (r23 C4).
            if live.stopping || Task.isCancelled { throw CancellationError() }
            self.notePictures(live, current, told: nil)
            let aim = self.aimContext(live.run)
            let prompt = self.activePrompt(scenes: scenes)
            var request = LLMRequest(feature: .agentChat, system: prompt.harnessSystem,
                instruction: prompt.harnessInstruction(turn: self.outgoingTurn(live.run), thread: self.history(excluding: live.run.turn.id),
                                                            aim: aim, steering: (live.run.steering + live.stagedSteering).map(AgentChatPrompt.json),
                                                            reviewLevel: self.reviewLevel, claude: self.mode == .claude,
                                                            recordingNotes: self.notesBlock(live.run.turn.request, aim: aim),
                                                            projectKit: self.project.styleKit, learnings: self.learningsBlock(live.run.turn)),
                schemaName: "agent_turn", schema: prompt.harnessSchema, maxOutputTokens: 4096, effort: self.effort,
                timeout: .seconds(120), tag: "agent-chat-session-v1")
            request.agentChatKeyApproved = self.keyApproved
            // A directing run's CLI may take its 45 minutes, and the app's checks on top (scene plan package 5, step 4).
            let clock = live.run.sceneClock
            request.runClock = LLMRunClock { clock.extra(over: .seconds(120), at: Date()) }
            var connection = host.connection
            connection.scenes = scenes
            request.harnessConnection = connection
            if !current.images.isEmpty { request.images = current.images.map(\.image) }
            self.markSent(live, current)
            return try await self.sendWithThoughts(request, in: live)
        }
        live.harnessTask = task
        do {
            let answer = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            await rpc.stop()
            guard await rpc.hasListedTools else { throw HarnessFailure.toolDiscovery }
            return answer
        } catch {
            await rpc.stop()
            throw error
        }
    }

    /// Sends the step's request, trying again after a network error or timeout. Each attempt builds the request again, so
    /// a mark whose frame was cut during the wait goes without it.
    private func complete(in live: LiveRun, _ build: () async throws -> LLMRequest) async throws -> RawCompletion {
        live.activeStep = .init(ordinal: 0, kind: nil, labelKey: "connector", targetClipID: nil, startedAt: now())
        refreshStatusAndNotify()
        defer { live.activeStep = nil; refreshStatusAndNotify() }
        let retries = [2, 8, 30]
        for seconds in retries {
            do { return try await sendWithThoughts(try await build(), in: live) }
            catch let error as LLMError where error == .network || error == .timeout {
                guard !live.stopping, !Task.isCancelled else { throw CancellationError() }
                try await delay(.seconds(seconds))
                guard !live.stopping, !Task.isCancelled else { throw CancellationError() }
            }
        }
        return try await sendWithThoughts(try await build(), in: live)
    }

    private func sendWithThoughts(_ original: LLMRequest, in live: LiveRun) async throws -> RawCompletion {
        let attempt = UUID()
        live.thoughtAttempt = attempt
        defer {
            live.thoughtAttempt = nil
            if !live.thoughtSummary.isEmpty { live.thoughtSummary = ""; refreshStatusAndNotify() }
        }
        var request = original
        request.thoughtObserver = LLMThoughtObserver { [weak self, weak live] text in
            guard let self, let live, live.thoughtAttempt == attempt, !live.stopping else { return }
            let summary = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
            guard !summary.isEmpty, summary != live.thoughtSummary else { return }
            live.thoughtSummary = summary
            self.refreshStatusAndNotify()
        }
        // Stop and cancellation are checked again right before the request goes out: nothing reaches the connector after a
        // stop, whatever was awaited while the request was built (#112).
        // The project must be writable, and the editor must hold this run's row, right before anything goes out (r25 E1,
        // II7): an Undo of Locate, for one, can take both away after admission. Otherwise the run stops here, its request
        // waiting behind Run on if it never went out. Asking may call the app, so Stop is checked after it.
        if !live.sentSinceAdmission, writeReason?() != nil || admitsRunningRow?(live.run.turn.id) == false {
            live.heldForWrite = true
            live.stopping = true
            throw LLMError.cancelled
        }
        // The gate's third point (#112).
        guard passesGate(live.epoch, live: live), !Task.isCancelled else { throw LLMError.cancelled }
        // The second of the row aim's two writers: the aim of what goes out, after rechecks, rebuilds and taken steers
        // (r19 W1). When it differs from the saved aim or from the row as it is now (an Undo can restore an older row or
        // take it away, r21 A4), it is committed to the row here, before the request goes out, with the same bounded save
        // as any checkpoint and no callback; the chat hears it once the send is under way. When the chat can't hold it, the
        // request doesn't go out (r20 Z1). The session runs on the main actor, so no proposal save can come between this
        // save and the send (r21 A6 is Windows only).
        let delivered = live.run.turn.request.aim
        let row = project.agentThread?.turns.first { $0.id == live.run.turn.id }
        let committing = savedAim(of: live.run.turn) != delivered || row?.state != .running || row?.request.aim != delivered
        if committing {
            let before = savedAims[live.run.turn.id]
            savedAims[live.run.turn.id] = SavedAim(aim: delivered)
            do { try save(live.run.turn, notify: false) } catch let error as AgentTurns.Refusal where error != .threadFull {
                // A row the editor left stopped is a write hold, not a full chat (ACCEPTANCE2).
                savedAims[live.run.turn.id] = before
                live.heldForWrite = true
                live.stopping = true
                throw LLMError.cancelled
            } catch {
                savedAims[live.run.turn.id] = before
                throw ChatFullAtGate()
            }
        }
        // An explicit aim needs no default clip, so no outside reader runs after the Stop check (r21 AA8).
        live.committed = Committed(live.run, scope: live.run.scope)
        // The request goes out: its steers count as sent, and its notices are told now (#114 Y5, I4).
        live.run.steering += live.stagedSteering
        live.stagedSteering.removeAll()
        live.undispatched.removeAll()
        live.unsentRequest = nil
        live.unsentAnswers = nil
        live.unsentSteer = nil
        live.sentSinceAdmission = true
        unsentTurnIDs.remove(live.run.turn.id)
        reachedConnectorTurnIDs.insert(live.run.turn.id)
        if let asked = live.run.answers { answeredQuestions[TurnKey(live.run.turn)] = asked }
        // Its row now closes an earlier question on its scope (r18 V4), and says the aim it went out with. The chat hears
        // that, and the picture and mark notices of what went out, once the send is under way, so no callback runs between
        // the last Stop check and the send (r20 Z1, r21 AA8).
        let notices = live.provisional
        live.provisional.removeAll()
        let refreshes = committing || !questions.isEmpty
        if refreshes || !notices.isEmpty {
            Task { @MainActor [weak self] in
                for notice in notices { notice() }
                if refreshes { self?.refreshStatusAndNotify() }
            }
        }
        return try await connector.send(request, model: model)
    }

    private func failure(_ error: Error, turn: AgentTurn) -> Status {
        let hasPendingChanges = turn.wasKept != true && turn.changes.contains { $0.state == .applied }
        return switch error as? LLMError {
        case .network where hasPendingChanges, .timeout where hasPendingChanges, .cliNetworkUnreachable where hasPendingChanges:
            .failed("Couldn't reach \(connector.id.rawValue). Your proposal is waiting for review.")
        case .modelNotFound(let name): .modelUnavailable(name)
        case .invalidOutput:
            .failed(connector.id == .codex ? "Codex's reply couldn't be read. What's done is pending."
                                          : "Claude's reply couldn't be read. What's done is pending.")
        case .network, .timeout: .failed("Couldn't reach \(connector.id.rawValue). Nothing changed in this step.")
        case .cancelled: .stopped
        default: .failed(actionMessage(error) ?? "The chat step failed. The project and paid output are intact.")
        }
    }

    /// What chat says about a failure the user can act on: sign in, wait, or pick another model. The words are fixed: a
    /// service's own text can hold a path, a plan or a local server has no key to limit, and a chat request holds more
    /// than the transcript.
    private func actionMessage(_ error: Error) -> String? {
        guard let error = error as? LLMError, let config = try? LLMCatalog(shared: shared).connector(connector.id) else { return nil }
        let cli = connector.id == .claudeCode ? "Claude Code" : connector.id == .codex ? "Codex" : nil
        let service = cli ?? config[ai: "label"].aiString ?? connector.id.rawValue
        switch error {
        case .planLimit:
            return "\(service) reported a usage limit. Check your account's usage and billing, or pick another agent. Your edits are saved."
        case .rateLimited(let after):
            let wait = after.map { "in \(Int(min(86400, max(0, $0.rounded(.up))))) s" } ?? "in a minute"
            return "\(service) is limiting requests. Try again \(wait). Your edits are saved."
        case .contextTooLong:
            return "This request is too large for the model. Pick a model with a larger context. Your edits are saved."
        case .cliSignedOut, .overloaded, .quotaExceeded, .unauthorized, .cliMissing, .cliTooOld, .cliNetworkUnreachable:
            return error.userMessage(label: service, installHint: config[ai: "cli"][ai: "installHint"].aiString ?? "",
                                     signInHint: config[ai: "cli"][ai: "signInHint"].aiString ?? "", cli: cli)
        default: return nil
        }
    }

    private var threadID: String { project.agentThread?.id ?? "agent-\(project.id)" }

    private func preflight() async -> Status? {
        let report = binding.flatMap { beginStatusProbe?($0) }
        let blocker = await checkConnector()
        if !Task.isCancelled {
            switch blocker {
            case .unavailable(let status): report?(status)
            case nil, .approvalRequired: report?(.ready)
            default: break
            }
        }
        return blocker
    }

    /// The prompt for a run: with the scene and music tools only while this busy period lists them.
    private func activePrompt(scenes: Bool) -> AgentChatPrompt { scenes ? scenePrompt ?? prompt : prompt }

    private func checkConnector() async -> Status? {
        // `sceneTools` changes only once the check knows the answer: it runs before every step, and another run of this
        // busy period may be answering a call meanwhile.
        guard [.claudeCode, .codex, .anthropic, .openai, .ollama, .lmstudio].contains(connector.id) else {
            return .unavailable(.unavailable(reason: "This connector isn't available for agent chat."))
        }
        let availability = await connector.status()
        guard availability != .cancelled, !Task.isCancelled else { return .stopped }
        guard availability == .ready else { return .unavailable(availability) }
        if connector.id.isLocalServer {
            // A local model's requests carry the whole run every step, the guide and every page again (scene plan package
            // 5, step 6): only connections that keep the conversation list the scene tools, so each thing is sent once.
            sceneTools = false
            return nil
        }
        let signIn: CLISignIn?
        switch connector.id {
        case .claudeCode, .codex: signIn = CLISignIn.agentChatBilling(await connector.knownCLIAuthMethod(), connector: connector.id)
        default: signIn = .apiKey
        }
        // The billing line follows what this check found, never the app's earlier probe (#112). It is set before any refusal,
        // so a sign-in the check can't classify shows "billing unknown", never the plan an earlier probe saw.
        let label = AgentChatBinding.billingLabel(connector.id, signIn: signIn)
        if binding?.connectorID == connector.id { binding?.billing = label }
        if let checked = binding ?? lastBinding, checked.connectorID == connector.id {
            checkedBillings[connector.id.rawValue + ":" + checked.cliPath] = .init(
                connector: connector.id, key: checked.key, signIn: signIn, label: label, sequence: BillingRecency.next(),
                cliPath: checked.cliPath)
        }
        guard let signIn else { return .unavailable(.unavailable(reason: "VoxClip couldn't tell how this connector is signed in.")) }
        sceneTools = scenes && (signIn != .apiKey || AgentScenes.onTokenBilledConnectors)
        guard signIn == .apiKey, !keyApproved else { return nil }
        return .approvalRequired(.init(connector: connector.id, model: model, estimatedUSD: estimatedUSD, threadID: threadID,
                                       bindingKey: lastBinding?.key ?? ""))
    }

    /// Saves a new or promoted turn's running row now, on the actor and before anything is sent, on both the step loop and
    /// the CLI session, so two requests can't claim the same last free row (#112). A transition that can't be saved never
    /// sends: false for any save failure. A run that ends without a saved terminal state settles its row again.
    private func admit(_ turn: AgentTurn) -> Bool {
        (try? save(turn, notify: false)) != nil
    }

    private enum ResumeAdmission { case admitted, full, held }

    /// A resume's stamped row, through the same bounded pass as a fresh turn's (#112). The editor accepts it before the
    /// session publishes a running row (ACCEPTANCE2). The caller keeps `resuming` pinned in `resumingRuns` for the save.
    private func admitResume(_ turn: AgentTurn, resuming: LiveRun) -> ResumeAdmission {
        guard let candidate = try? AgentTurns.resume(turn, in: project, pinned: pinnedTurnIDs) else { return .full }
        if let acceptResume {
            guard let accepted = acceptResume(candidate),
                  accepted.agentThread?.turns.contains(where: { $0.id == turn.id && $0.state == .running }) == true else {
                resuming.heldForWrite = true
                recordResumable(resuming)
                return .held
            }
            project = accepted
            projectRevision &+= 1
            return .admitted
        }
        project = candidate
        projectRevision &+= 1
        return .admitted
    }

    /// The run ended without a saved terminal state (#112): its terminal save failed, or a CLI couldn't reach VoxClip's
    /// tools. The row falls back to its last saved checkpoint with a terminal state, or goes when it is an empty
    /// reservation, so no saved row is left running without a live run. Its paid events and changes stay.
    private func settleUnsaved(_ live: LiveRun, stopped: Bool) {
        // A row that stays keeps its events and the aim the gate committed to it, which has passed the same bounds; nothing
        // changes it after this settle's retention and validation (r19 U3, r20 Z1).
        guard let next = try? AgentTurns.settleUnsaved(project, turnId: live.run.turn.id, stopped: stopped, at: now(), pinned: pinnedTurnIDs)
        else { return }
        guard next != project else { return }
        project = next
        projectRevision &+= 1
        onChange?()
    }

    private func finish(_ live: LiveRun, status outcome: Status) throws {
        switch outcome {
        case .finished:
            live.run.turn.completedAt = now()
            let hasUnboundVersions = live.run.turn.changes.contains { $0.state == .applied && $0.hasAlternates && $0.patch.isEmpty }
            live.run.turn.state = (mode == .claude && !hasUnboundVersions) ||
                (live.run.turn.changes.isEmpty && live.run.turn.offers.isEmpty) ? .kept : .pending
        case .question(let question):
            // A question ends its turn: it is finished, and its rows wait for review as usual (#114 round 8). The card is
            // recorded before the save, so whoever the save tells sees the open question.
            live.run.turn.completedAt = now()
            live.run.turn.state = live.run.turn.changes.isEmpty && live.run.turn.offers.isEmpty ? .kept : .pending
            questions[TurnKey(live.run.turn)] = question
        case .failed, .modelUnavailable:
            live.run.turn.state = live.run.turn.changes.isEmpty ? .failed : .partial
        default:
            live.run.turn.state = .stopped
        }
        try save(live.run.turn)
    }

    /// The aim a save of `turn`'s row writes (r19 W1): for a running row, what admission or the connector gate wrote last;
    /// any other row keeps its own.
    func savedAim(of turn: AgentTurn) -> AgentAim? {
        guard let saved = savedAims[turn.id] else { return turn.request.aim }
        return saved.aim
    }

    @discardableResult
    func save(_ turn: AgentTurn, in candidate: Project? = nil, appliedProposal: Bool = false,
              queuedBefore: String? = nil, notify: Bool = true) throws -> Project? {
        var basis = candidate ?? project
        let thread = basis.agentThread ?? AgentThread(id: "agent-\(project.id)", mode: mode)
        var checkpoint = turn
        checkpoint.request.aim = savedAim(of: turn)
        if let current = thread.turns.first(where: { $0.id == turn.id }) {
            checkpoint.events = current.events
            let currentOffers = Dictionary(uniqueKeysWithValues: current.offers.map { ($0.id, $0) })
            checkpoint.offers = turn.offers.map { currentOffers[$0.id] ?? $0 }
        }
        basis.agentThread = thread
        let previous = project
        let next = try AgentTurns.record(checkpoint, in: basis, threadId: thread.id, pinned: pinnedTurnIDs,
                                         queuedBefore: queuedBefore)
        project = next
        projectRevision &+= 1
        let saved: Project?
        if appliedProposal, let saveProposal { saved = saveProposal(next) } else { saved = next }
        if project == next { project = saved ?? previous }
        if notify { onChange?() }
        return saved
    }

    var mode: AgentThread.Mode { project.agentThread?.mode ?? defaultMode }

    var openClipID: String? { context.clipID ?? project.edits.clips.first(where: \.selected)?.id }

    private func setPreflightStatus(_ value: Status) {
        if activeRuns.isEmpty {
            lastActivityTurnID = nil
            lastActivityStartedAt = nil
            lastActivityEndedAt = nil
            lastFinishedSteps = []
        }
        lastTerminalStatus = value
        refreshStatusAndNotify()
    }

    private func refreshStatusAndNotify() {
        clearApprovalIfIdle()
        let computed: Status
        if let primary = primaryLiveRun {
            computed = .running(primary.progress, step: primary.step)
        } else if let approval = approvalBanner {
            computed = .approvalRequired(approval)
        } else {
            // A question ends its turn (#114), so it shows as that turn's last status; the cards carry open questions.
            computed = lastTerminalStatus
        }
        status = computed
        onChange?()
    }

    private func finishIdleIfNeeded() {
        // The one place a busy period ends (#112): the drain settled with nothing left, so the next edge reads the
        // provider again.
        if binding != nil, !isBusy { binding = nil }
        if !entryWaiters.isEmpty {
            var remaining: [EntryWaiter] = []
            var ready: [EntryWaiter] = []
            for waiter in entryWaiters {
                let active = waiter.cancelled
                    ? isEntryRunning(waiter.requestID)
                    : isScopeRunning(waiter.scope, requestID: waiter.requestID)
                if active { remaining.append(waiter) }
                else { ready.append(waiter) }
            }
            entryWaiters = remaining
            for waiter in ready { waiter.continuation.resume() }
        }
        guard !isRunning, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func beginActivityStep(_ call: AgentChatReply.Call, in live: LiveRun) {
        let kind = HarnessTool(rawValue: call.tool)
        var target = call.args[ai: "clipId"].aiString
        if kind == .proposeTimeline, case .array(let timelines) = call.args[ai: "timelines"] {
            let targets = Set(timelines.compactMap { $0[ai: "clipId"].aiString })
            target = targets.count == 1 ? targets.first : nil
        }
        // A look at the finished picture has its own label (scene plan, package 2): "Checking the finished picture".
        let labelKey = kind == .readFrames && call.args[ai: "picture"] == .string("finished") ? "read_frames.finished" : call.tool
        live.activeStep = .init(ordinal: live.finishedSteps.count + 1, kind: kind,
                                labelKey: labelKey, targetClipID: target, startedAt: now())
        refreshStatusAndNotify()
    }

    private func finishActivityStep(in live: LiveRun) {
        guard let activeStep = live.activeStep else { return }
        live.finishedSteps.append(.init(step: activeStep, endedAt: now()))
        live.activeStep = nil
        refreshStatusAndNotify()
    }

    func appendCheck(_ line: String, to turn: inout AgentTurn) {
        turn.check = .init(ok: false, lines: (turn.check?.lines ?? []) + [line])
    }

    static func readCheck(_ value: JSONValue) -> AgentTurn.Check? {
        guard let ok = value[ai: "ok"].aiBool else { return nil }
        return .init(ok: ok, lines: value[ai: "lines"].aiArray.compactMap { $0.aiString ?? $0[ai: "text"].aiString })
    }

    /// The bounds a step-loop tool call is checked against (#114 I7, V3): the run as the steers accepted while its reply was
    /// on its way would aim it. They bound that one call only and never change the run's request, which moves only when a
    /// steer crosses the gate (r19 W1, r20 Z2). A Claude Code or Codex session gets its steers only at its start, so a steer
    /// pending there never bounds its tools.
    /// The steps a run may take: the session's 8, a directing run's 40, or only the one after its 45 minutes ran out.
    private func stepLimit(_ run: Run) -> Int {
        min(run.lastStep ?? .max, run.directing ? max(stepBudget, AgentScenes.directingSteps) : stepBudget)
    }

    /// A directing run's phase from its live step (step 4), for the screens of package 7; nil for any other run.
    private static func scenePhase(_ live: LiveRun) -> AgentScenePhase? {
        guard live.run.directing else { return nil }
        switch live.activeStep?.labelKey {
        case SceneTool.writeScene.rawValue?, SceneTool.editScene.rawValue?: return .checking
        case "read_frames.finished"?:
            let looks = live.activeStep?.targetClipID.map { live.run.finishedLooks[$0, default: 0] } ?? 0
            return .looking(number: looks + 1, of: AgentScenes.directingLooks)
        default: return live.run.pageAttempts > 0 ? .correcting : .writing
        }
    }

    func toolBounds(_ run: Run) -> Run {
        guard let live = activeRuns[run.requestID], live.activeHarness == nil else { return run }
        var bounded = run
        retarget(&bounded, from: live.pendingSteering)
        return bounded
    }

    /// Points the working run at the newest aim among `steers` (r19 W1). It never saves: the saved row gets that aim only when
    /// a request carrying it crosses the connector gate.
    private func retarget(_ run: inout Run, from steers: [Steer]) {
        guard let steered = steers.last(where: { $0.request.aim != nil }), let requested = steered.request.aim else { return }
        let aim = sendable(requested)
        guard aim != run.turn.request.aim else { return }
        run.turn.request.aim = aim
        run.range = AgentAimBounds.resolveRange(aim, project: project)
        // The row as it was when the steer was accepted: one kept, chosen or undone since makes the revision stale (#114 V3).
        run.aimedChange = steered.row
    }

    /// A mark goes out at its source frame's place on the clip clock; a mark whose frame was cut goes out as the clip aim,
    /// with no image or coordinates (ADR-R48).
    private func sendable(_ aim: AgentAim) -> AgentAim {
        guard aim.kind == .mark else { return aim }
        return aim.resolvingMark(in: project) ?? .clip(aim.clipId)
    }

    /// A queued message or steer re-checks its mark when it goes out, not when it was queued: a mark whose frame was cut
    /// meanwhile goes as the clip aim, with no image or coordinates, returned as `cut` so the caller says so.
    private func outgoing(_ request: AgentTurn.Request) -> (request: AgentTurn.Request, cut: AgentAim?) {
        guard let aim = request.aim, aim.kind == .mark else { return (request, nil) }
        var request = request
        let sent = sendable(aim)
        request.aim = sent
        return (request, sent.kind == .mark ? nil : sent)
    }

    private func aimContext(_ run: Run) -> JSONValue {
        run.range?.context ?? AgentAimContext.build(run.turn.request.aim ?? .clip(run.scope.clipID ?? openClipID), project: project)
    }

    /// Every request checks the run's marks again as it goes out, retries included: the turn's own, each steer's and each
    /// picture's. A mark whose frame was cut since goes as its clip aim, with no picture or coordinates, and the composer
    /// says so (ADR-R48). True when a picture was dropped because its mark was cut.
    @discardableResult
    private func recheckMarks(_ live: LiveRun, pictures: inout MarkPictures) -> Bool {
        var run = live.run
        defer { live.run = run }
        var cut: AgentAim?
        func recheck(_ aim: inout AgentAim?) {
            guard let mark = aim, mark.kind == .mark else { return }
            let sent = sendable(mark)
            aim = sent
            if sent.kind != .mark, cut == nil { cut = sent }
        }
        recheck(&run.turn.request.aim)
        recheck(&run.ownAim)
        for index in run.steering.indices { recheck(&run.steering[index].aim) }
        for index in live.stagedSteering.indices { recheck(&live.stagedSteering[index].aim) }
        let dropped = pictures.images.map { sendable($0.aim) }.filter { $0.kind != .mark }
        if !dropped.isEmpty { pictures.images.removeAll { sendable($0.aim).kind != .mark } }
        // A mark cut at this check is retired for the step: its message now carries only the clip, so restoring the frame
        // doesn't bring its picture back (#114 L3).
        for aim in pictures.marks where sendable(aim).kind != .mark && !pictures.isRetired(aim) { pictures.retired.append(aim) }
        if let cut = cut ?? dropped.first { live.provisional.append { [weak self] in self?.onMarkCut?(cut) } }
        return !dropped.isEmpty
    }

    private var storedReviewLevel: AgentReviewLevel = .balanced
    /// The creator's review level, read at each step, never cached from the last send (#112).
    public var readReviewLevel: (@MainActor () -> AgentReviewLevel)?
    public var reviewLevel: AgentReviewLevel {
        get { readReviewLevel?() ?? storedReviewLevel }
        set { storedReviewLevel = newValue }
    }

    /// Each marked picture travels with the message that carried the mark: the first message or a steer, at any step, in
    /// order, at most `maxMarkPictures` per request. Each picture goes once per run. Without an image, the step's prompt still
    /// carries the mark's time and coordinates; marks past the cap go that way and the composer says so. These are the
    /// step's new marks; `fillPictures` takes their pictures. Takes the run's live record, not an `inout Run`: a Stop can
    /// read the run while a marked frame is decoded.
    private func newMarkPictures(_ live: LiveRun) async -> MarkPictures {
        var marks: [AgentAim] = []
        for aim in live.run.outgoingMarks
        where !live.run.sentMarks.contains(where: { aim.isSameMark($0) }) && !marks.contains(where: { aim.isSameMark($0) }) {
            marks.append(aim)
        }
        live.run.outgoingMarks = []
        guard !marks.isEmpty else { return .init(marks: [], capturing: false) }
        let supportsImages = await connector.supportsImages()
        return .init(marks: marks, capturing: markedFrame != nil && supportsImages)
    }

    /// Takes pictures down the step's marks until `maxMarkPictures` are held. A picture whose mark was cut since is dropped
    /// first, and a cut mark or a picture that can't be taken leaves its place to the next mark (#114 PW5, K3).
    private func fillPictures(_ pictures: inout MarkPictures, in live: LiveRun) async {
        while true {
            pictures.images.removeAll { sendable($0.aim).kind != .mark }
            guard pictures.images.count < Self.maxMarkPictures, pictures.hasMore, !live.stopping, !Task.isCancelled else { return }
            let aim = pictures.marks[pictures.next]
            pictures.next += 1
            guard sendable(aim).kind == .mark, !pictures.isRetired(aim) else { continue }
            if let image = await markImage(aim, in: live) { pictures.images.append((aim, image)) }
            else if pictures.capturing, !live.stopping, !Task.isCancelled { pictures.unavailable.append(aim) }
        }
    }

    /// Only a picture that goes out counts as sent: one past the cap, or one whose mark was cut before the request was
    /// ready, sends its picture when it is steered again (#114 K3).
    private func markSent(_ live: LiveRun, _ pictures: MarkPictures) {
        for picture in pictures.images where !live.run.sentMarks.contains(where: { picture.aim.isSameMark($0) }) {
            live.run.sentMarks.append(picture.aim)
        }
    }

    /// A step's pictures: its new marks in order, whether the connector takes pictures, the pictures held, the marks whose
    /// picture couldn't be taken and how far down the marks the captures have gone. Each run keeps its own (#112), so one
    /// run's cut mark never retires another run's picture.
    private struct MarkPictures {
        let marks: [AgentAim]
        let capturing: Bool
        var images: [(aim: AgentAim, image: LLMImage)] = []
        var unavailable: [AgentAim] = []
        var next = 0
        /// The marks a check found cut: their messages carry only the clip for the rest of the step.
        var retired: [AgentAim] = []
        var hasMore: Bool { next < marks.count }
        func isRetired(_ aim: AgentAim) -> Bool { retired.contains { aim.isSameMark($0) } }
    }

    /// What the request's pictures came to after the final check, counted from what it carries: a mark whose picture couldn't
    /// be taken goes as its position, and past the limit the composer says how many pictures went and how many marks went as
    /// positions. Both are told only if the request goes out (#114 I1, I4), and a retry tells each only if it says something
    /// other than what was already `told` (#114 PM1, PW2).
    @discardableResult
    private func notePictures(_ live: LiveRun, _ pictures: MarkPictures, told: PictureCounts?) -> PictureCounts {
        let run = live.run
        let kept = pictures.images
        // Only a mark whose place is in the request counts: whether it still resolves in the project says nothing about what
        // went (#114 J3).
        let carried = ([run.turn.request.aim, run.ownAim] + (run.steering + live.stagedSteering).map(\.aim)).compactMap { $0 }.filter { $0.kind == .mark }
        func isCarried(_ aim: AgentAim) -> Bool { carried.contains { aim.isSameMark($0) } }
        let counts = PictureCounts(missing: pictures.unavailable.first(where: isCarried), pictures: kept.count,
                                   positions: pictures.marks.filter { aim in isCarried(aim) && !kept.contains { aim.isSameMark($0.aim) } }.count)
        if let missing = counts.missing, missing != told?.missing {
            live.provisional.append { [weak self] in self?.onPictureUnavailable?(missing) }
        }
        if pictures.capturing, pictures.marks.count > Self.maxMarkPictures, counts.positions > 0,
           counts.pictures != told?.pictures || counts.positions != told?.positions {
            live.provisional.append { [weak self] in self?.onPicturesCapped?(counts.pictures, counts.positions) }
        }
        return counts
    }

    /// What a request's picture notices said: the first mark without its picture, and how many pictures and positions went.
    private struct PictureCounts {
        let missing: AgentAim?
        let pictures: Int
        let positions: Int
    }

    /// The run's request is going out: its notices are told now (#114 I4).
    private func markImage(_ aim: AgentAim?, in live: LiveRun) async -> LLMImage? {
        guard let aim, aim.kind == .mark, aim.shape?.region != nil, let markedFrame, await connector.supportsImages(),
              !live.stopping, !Task.isCancelled, let image = await markedFrame(aim), !live.stopping, !Task.isCancelled,
              image.mediaType == "image/jpeg", image.width > 0, image.height > 0, max(image.width, image.height) <= 320 else { return nil }
        return image
    }

    private func notesBlock(_ request: AgentTurn.Request, aim: JSONValue) -> String {
        guard !project.notes.isEmpty else { return "" }
        if request.aim?.kind == .words {
            let words = aim[ai: "words"].aiArray
            if let start = words.compactMap({ $0[ai: "start"].aiDouble }).min(),
               let end = words.compactMap({ $0[ai: "end"].aiDouble }).max() {
                return RecordingNotes.requestBlock(project, near: start...end)
            }
        }
        if let edited = aim[ai: "start"].aiDouble ?? aim[ai: "seconds"].aiDouble,
           let target = request.aim, let timeline = AgentAimContext.timeline(project, clipID: target.clipId) {
            let first = timeline.sourceTime(edited)
            let last = timeline.sourceTime(aim[ai: "end"].aiDouble ?? edited)
            return RecordingNotes.requestBlock(project, near: min(first, last)...max(first, last))
        }
        let attached = request.context.first { $0.kind == .timeRange }
        let range = (attached?.startSeconds ?? context.playhead).flatMap { start -> ClosedRange<Double>? in
            guard start.isFinite else { return nil }
            let end = attached?.endSeconds ?? start
            return start...max(start, end.isFinite ? end : start)
        }
        return RecordingNotes.requestBlock(project, near: range)
    }

    private func skillNames(_ store: LearningsStore) -> [String] {
        SkillLibrary.load(shared: shared.root, data: store.data).entries.filter { $0.reason == nil }.map(\.name)
    }

    private func learningsBlock(_ turn: AgentTurn) -> JSONValue? {
        guard let learnings else { return nil }
        return AgentLearning.requestBlock(turnId: turn.id, skills: skillNames(learnings), thread: project.agentThread)
    }

    /// Stores a valid offer from the turn's final step. An invalid offer, or a learnings file VoxClip can't read, drops it.
    private func recordLearning(_ value: JSONValue, turn: AgentTurn) {
        guard let learnings else { return }
        var turns = project.agentThread?.turns ?? []
        if let index = turns.firstIndex(where: { $0.id == turn.id }) { turns[index] = turn } else { turns.append(turn) }
        guard let offer = AgentLearning.offer(value, skills: Set(skillNames(learnings)), turns: turns) else { return }
        _ = try? learnings.add(offer, projectId: project.id, turnId: turn.id, connector: turn.connector, model: turn.model, at: now())
    }

    /// The turn as its request carries it: an answer goes with its question, and a message whose mark is no longer the run's
    /// aim carries that mark itself (#114 round 8, J3). The transcript keeps the answer alone.
    private func outgoingTurn(_ run: Run) -> AgentTurn {
        var turn = run.turn
        turn.request.aim = run.ownAim.flatMap { $0 != run.turn.request.aim ? $0 : nil }
        if let question = run.question { turn.request.text = Self.answerMessage(question: question, answer: turn.request.text) }
        return turn
    }

    /// The step's request, built from the checked run with nothing awaited, so what it carries is what the check found.
    private func makeRequest(_ run: Run, digest projectDigest: JSONValue, steering: [AgentTurn.Request]? = nil) -> LLMRequest {
        var message = outgoingTurn(run).request
        if message.styleKit == nil { message.styleKit = project.styleKit }
        let aim = aimContext(run)
        let prompt = activePrompt(scenes: sceneTools)
        let instruction = prompt.instruction(digest: projectDigest, thread: history(excluding: run.turn.id),
                                             message: message, aim: aim, results: run.results,
                                             steering: (steering ?? run.steering).map(AgentChatPrompt.json), feedback: run.feedback, reviewLevel: reviewLevel, claude: mode == .claude,
                                             recordingNotes: notesBlock(run.turn.request, aim: aim), learnings: learningsBlock(run.turn))
        var request = LLMRequest(feature: .agentChat, system: prompt.system, instruction: instruction, schemaName: prompt.schemaName,
                                 schema: prompt.schema, maxOutputTokens: run.directing ? AgentScenes.directingOutputTokens : 4096,
                                 effort: effort, timeout: .seconds(120),
                                 tag: "agent-chat-v3", images: run.images)
        request.agentChatKeyApproved = keyApproved
        return request
    }
}
