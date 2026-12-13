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

    /// An answer's identity (#112), from acceptance until the send gate consumes it: the asking turn, its question's key and
    /// text, and the asking turn's aim. An answer refused or stopped before it went out comes back with it, keyed by its
    /// question and never as a steer.
    public struct AnswerIdentity: Equatable, Sendable {
        public let turnID: String
        public let key: String
        public let question: String
        public let aim: AgentAim?

        public init(turnID: String, key: String, question: String, aim: AgentAim?) {
            self.turnID = turnID
            self.key = key
            self.question = question
            self.aim = aim
        }
    }

    /// A refusal returned before the chat accepted the request (#112): its reason and, when the chat took the request as an
    /// answer, the question it answered.
    public struct Refusal: Equatable, Sendable {
        public let reason: String
        public let answer: AnswerIdentity?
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
                scope: live.run.scope,
                requestText: live.run.turn.request.text,
                progress: live.progress,
                step: live.step,
                startedAt: live.startedAt,
                activeStep: live.activeStep,
                finishedSteps: live.finishedSteps,
                thoughtSummary: live.thoughtSummary,
                stopping: live.stopping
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

    public var openQuestions: [AgentChatActivity.PausedQuestion] {
        scheduler.paused.compactMap { entry in
            guard let paused = pausedRuns[entry.id], let question = paused.pendingQuestion else { return nil }
            return AgentChatActivity.PausedQuestion(
                turnID: paused.run.turn.id,
                requestID: paused.run.requestID,
                scope: paused.run.scope,
                question: question,
                answerKey: Self.answerKey(paused.run.turn.id, ordinal: paused.questionOrdinal)
            )
        }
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
        if let primary = primaryLiveRun {
            return .init(state: status, turnID: primary.run.turn.id, startedAt: primary.startedAt, endedAt: nil,
                         activeStep: primary.activeStep, finishedSteps: primary.finishedSteps, workers: visible,
                         thoughtSummary: primary.thoughtSummary, runningTurns: running, queuedTurns: queued, pausedQuestions: questions,
                         stoppableRequestCount: stoppableRequestCount, approvalBanner: approvalBanner, neededApproval: neededApproval)
        }
        return .init(state: status, turnID: lastActivityTurnID, startedAt: lastActivityStartedAt, endedAt: lastActivityEndedAt,
                     activeStep: nil, finishedSteps: lastFinishedSteps, workers: visible, thoughtSummary: "",
                     runningTurns: running, queuedTurns: queued, pausedQuestions: questions,
                     stoppableRequestCount: stoppableRequestCount, approvalBanner: approvalBanner, neededApproval: neededApproval)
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
    public var saveProposal: ((Project) -> Project?)?
    /// The creator's learnings (#113). When set, each request carries the skills and recent decisions, and a valid
    /// `learn` offer on a finished turn is added here. Nil sends neither and drops every offer.
    public var learnings: LearningsStore?

    let shared: SharedResources
    /// The connector of the pinned binding, or of the latest busy period while idle.
    private(set) var connector: any LLMConnector
    public var markedFrame: (@MainActor (AgentAim) async -> LLMImage?)?
    /// Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile; the
    /// composer then asks the creator to mark it again.
    public var onMarkCut: (@MainActor () -> Void)?
    /// Called when more marked messages go out in one request than it can carry pictures for; the rest go as their
    /// positions, and the composer says so.
    public var onPicturesCapped: (@MainActor () -> Void)?
    /// The most marked pictures one request carries (ADR-R48).
    public static let maxMarkPictures = 3
    private var model: String
    private var effort: Effort
    private let stepBudget: Int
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
    let music: HarnessMusicLibrary?
    let check: (@Sendable (Project, String, [String]) async throws -> JSONValue)?
    private let delay: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private let prompt: AgentChatPrompt

    var scheduler: AgentChatScheduler
    private var nextRequestOrdinal = 0
    private var nextTurnOrdinal = 0
    private var pendingRequests: [String: (request: AgentTurn.Request, turnID: String?)] = [:]
    private var awaitingResume = false { didSet { syncPromotionHold() } }
    public var needsResume: Bool { awaitingResume && !scheduler.queued.isEmpty }
    private var activeRuns: [String: LiveRun] = [:]
    private var pausedRuns: [String: LiveRun] = [:]
    private var resumingRuns: [String: LiveRun] = [:]
    private var resumableRun: LiveRun?
    /// Turns a check stopped at a step boundary because the thread needed spending approval, in the order they stopped.
    /// Allow resumes them before the queue runs (#112).
    private var approvalStoppedRuns: [LiveRun] = []
    private var preflightingIDs: Set<String> = []
    private var preflightStoppingIDs: Set<String> = []
    /// Checks the composer's Stop caught (#112). Stop holds the queue and never loses input, so a request it caught before
    /// it started goes back to the held queue; a caller's own cancellation isn't Stop and drops its request as before. The
    /// stop epoch can't tell these apart: both cancel the check's task, and Run on may have re-stamped the entry since.
    private var stopHeldIDs: Set<String> = []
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

    /// Whether any work waits for the thread's approval: a queued request, an open question, or a turn its check stopped.
    private var hasApprovalWaiters: Bool {
        !scheduler.queued.isEmpty || !pausedRuns.isEmpty || !approvalStoppedRuns.isEmpty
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
    private var entryWaiters: [EntryWaiter] = []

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
        var images: [LLMImage] = []
        /// The steers that went out in this run, rendered into each request after their marks are checked again.
        var steering: [AgentTurn.Request] = []
        var pendingSteering: [AgentTurn.Request] = []
        var feedback: String? = nil
        var refusal: String? = nil
        var refusedTool: String? = nil
        var didMatchRetry = false
        var claims: [String] = []
        var asked = false
        /// The marks whose pictures already went out in this run; a steer with a new mark sends its own (ADR-R48).
        var sentMarks: [AgentAim] = []
        /// The marks on the messages going out with the next request, in order: the turn's own, then each steer's.
        var outgoingMarks: [AgentAim] = []
    }

    private final class LiveRun {
        var run: Run
        var pendingSteering: [AgentTurn.Request] = []
        /// How many questions this run has paused on; the latest names its answer's key (#112).
        var questionOrdinal = 0
        /// The admitted answer still waiting to go out, by its acceptance, and whose answer it is (#112). The send gate
        /// consumes it; until then a Stop or refusal hands it back as an answer, never as a steer.
        var inFlightAnswer: (acceptance: UInt64?, identity: AnswerIdentity)?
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
        var pendingQuestion: Question?
        /// The answer going out as the turn resumes, and the question it answers (#112). A check that fails or needs spending
        /// approval reopens the question; Stop ends it. Either way the answer comes back in the quote.
        var pendingAnswer: AgentTurn.Request?
        var answeredQuestion: Question?
        /// The steers (and an answer) taken for the next request that haven't reached the connector yet. A stop hands them
        /// back to the composer with the pending ones (#112).
        var undispatched: [AgentTurn.Request] = []
        /// The stop epoch the creator action that started this run was taken under (#112): the gate compares it.
        var epoch: UInt64 = 0
        /// A fresh request's own text until its first connector send (#112). A run stopped before that send ends stopped,
        /// and this comes back in the quote, so its input is never lost.
        var unsentRequest: AgentTurn.Request?
        /// The saved queued row the request was admitted from, if any (#112): its refusal names it, so a reload that brings
        /// that row back replaces the quoted copy.
        var unsentSourceTurnID: String?

        init(run: Run, startedAt: Date) {
            self.run = run
            self.startedAt = startedAt
        }
    }

    /// One session per chat (#112): the app makes it when the chat attaches and never replaces it. `provider` is read only
    /// at each idle → busy edge, and its binding is pinned until the session is idle again.
    public init(project: Project, shared: SharedResources, provider: @escaping @MainActor () -> AgentChatProvision,
                stepBudget: Int = 8, context: Context = .init(), projectURL: URL? = nil,
                decodeFrames: (@Sendable (URL, [Double]) async throws -> [HarnessResult.Frame])? = nil,
                music: HarnessMusicLibrary? = nil,
                check: (@Sendable (Project, String, [String]) async throws -> JSONValue)? = nil,
                now: @Sendable @escaping () -> Date = { Date() },
                delay: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                agentWorkers: AgentChatWorkers = .init()) throws {
        self.project = project; self.shared = shared; self.provider = provider
        // It starts unbound: only an idle → busy edge reads the provider (#112).
        connector = UnboundConnector(reason: ""); model = ""; effort = .high; defaultMode = .propose; estimatedUSD = nil
        self.agentWorkers = agentWorkers
        self.scheduler = AgentChatScheduler(maxConcurrent: AgentChatScheduler.defaultMaxConcurrent)
        self.stepBudget = max(1, stepBudget); self.storedContext = context
        self.projectURL = projectURL; self.decodeFrames = decodeFrames
        self.music = music; self.check = check; self.delay = delay; self.now = now
        prompt = try AgentChatPrompt(shared: shared)
        restorePersistedQueuedTurns()
    }

    /// A session whose every busy period runs on one connector: the provider always gives this binding.
    public convenience init(project: Project, shared: SharedResources, connector: any LLMConnector, model: String,
                            effort: Effort = .high, stepBudget: Int = 8, defaultMode: AgentThread.Mode = .propose,
                            estimatedUSD: ClosedRange<Decimal>? = nil,
                            context: Context = .init(), projectURL: URL? = nil,
                            decodeFrames: (@Sendable (URL, [Double]) async throws -> [HarnessResult.Frame])? = nil,
                            music: HarnessMusicLibrary? = nil,
                            check: (@Sendable (Project, String, [String]) async throws -> JSONValue)? = nil,
                            now: @Sendable @escaping () -> Date = { Date() },
                            delay: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                            agentWorkers: AgentChatWorkers = .init()) throws {
        let fixed = AgentChatBinding(connectorID: connector.id, model: model, effort: effort, estimatedUSD: estimatedUSD,
                                     defaultMode: defaultMode)
        try self.init(project: project, shared: shared, provider: { .bound(fixed, connector) }, stepBudget: stepBudget,
                      context: context, projectURL: projectURL, decodeFrames: decodeFrames, music: music, check: check,
                      now: now, delay: delay, agentWorkers: agentWorkers)
    }

    /// Busy (#112), the one derivation: work runs, checks its connector, was promoted and not yet launched, resumes, waits
    /// unheld in the queue, or a question is open. Held work (waiting for approval or for Run on, a held resume included)
    /// isn't busy and pins nothing.
    public var isBusy: Bool {
        !scheduler.running.isEmpty || !scheduler.paused.isEmpty || !activeRuns.isEmpty || !preflightingIDs.isEmpty
            || !pausedRuns.isEmpty || (!scheduler.queued.isEmpty && !scheduler.holdsPromotion)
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
        for live in approvalStoppedRuns where resumableRun === live { resumableRun = nil }
        approvalStoppedRuns.removeAll()
        if !scheduler.queued.isEmpty { awaitingResume = true }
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
            started = scheduler.schedule()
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
            // Saved requests take acceptance numbers in file order before any new send (#112); none are written back.
            pendingRequests[turn.id] = (accepted(turn.request), turn.id)
            entryEpochs[turn.id] = stopEpoch
            scheduler.enqueueWithoutScheduling(.init(id: turn.id, scope: scope))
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

    /// The answer's check failed or found the thread needs approval: the question opens again and the answer comes back in
    /// the quote with `reason` (#112), never kept where nothing shows it.
    private func reopenQuestion(_ live: LiveRun, id: String, reason: String) {
        resumingRuns.removeValue(forKey: id)
        guard scheduler.running.contains(where: { $0.id == id }) else { return }
        scheduler.pause(id: id)
        handBackAnswer(live, reason: reason)
        live.pendingQuestion = live.answeredQuestion
        live.answeredQuestion = nil
        pausedRuns[id] = live
    }

    /// Stop or cancellation during an answer's check (#112): the question ends with its turn, and the answer and any steers
    /// come back in the quote. Returns what starts in its place.
    private func endAnswering(_ live: LiveRun, id: String) -> [AgentChatScheduler.Entry] {
        resumingRuns.removeValue(forKey: id)
        handBackAnswer(live, reason: Self.stoppedBeforeSentReason)
        handBackSteers(live)
        live.answeredQuestion = nil
        lastTerminalStatus = .stopped
        // The owner transition ends before the save notifies (#112).
        let next = releaseSlot(id)
        if var current = project.agentThread?.turns.first(where: { $0.id == live.run.turn.id }), current.state == .running {
            current.state = .stopped
            _ = try? save(current)
        }
        return next
    }

    /// Frees an entry's slot. Its followers start only while nothing holds the queue.
    private func releaseSlot(_ id: String) -> [AgentChatScheduler.Entry] {
        if approvalNeeded == nil && !awaitingResume { return scheduler.stop(id: id) }
        scheduler.stopWithoutScheduling(id: id)
        return []
    }

    /// An answer handed back is keyed by its question, carries that question, and keeps the asking turn's aim, whatever clip
    /// was open when it was given (#112).
    private func handBackAnswer(_ live: LiveRun, reason: String, question: Question? = nil) {
        if let answer = live.pendingAnswer {
            refuseAnswer(answer, as: answerIdentity(live, question: question ?? live.answeredQuestion ?? live.pendingQuestion), reason: reason)
        }
        live.pendingAnswer = nil
    }

    /// Whose answer `live`'s current question takes (#112): keyed by the turn and the question's ordinal, with the asking
    /// turn's aim.
    private func answerIdentity(_ live: LiveRun, question: Question?) -> AnswerIdentity {
        AnswerIdentity(turnID: live.run.turn.id, key: Self.answerKey(live.run.turn.id, ordinal: live.questionOrdinal),
                       question: question?.text ?? "", aim: Self.handBackAim(live, own: nil))
    }

    private func refuseAnswer(_ answer: AgentTurn.Request, as identity: AnswerIdentity, reason: String) {
        var answer = answer
        answer.aim = identity.aim
        refuse(answer, reason: reason, key: identity.key, questionTurnID: identity.turnID,
               question: identity.question.isEmpty ? nil : identity.question)
    }

    /// The aim a steer or an answer handed back from `live` keeps (#112): its own, otherwise the steered or asking turn's,
    /// so Edit sends it to the same clip whatever is open then.
    private static func handBackAim(_ live: LiveRun, own: AgentAim?) -> AgentAim? {
        own ?? live.run.turn.request.aim ?? live.run.scope.clipID.map { AgentAim.clip($0) }
    }

    private func refuseSteer(_ item: AgentTurn.Request, from live: LiveRun, reason: String) {
        // The admitted answer that hasn't gone out yet comes back as the answer it is (#112).
        if let inFlight = live.inFlightAnswer, inFlight.acceptance == item.acceptance {
            live.inFlightAnswer = nil
            refuseAnswer(item, as: inFlight.identity, reason: reason)
            return
        }
        var item = item
        item.aim = Self.handBackAim(live, own: item.aim)
        refuse(item, reason: reason)
    }

    private func handBackSteers(_ live: LiveRun) {
        for item in live.undispatched + live.pendingSteering { refuseSteer(item, from: live, reason: Self.stoppedBeforeSentReason) }
        live.undispatched.removeAll()
        live.pendingSteering.removeAll()
    }

    /// A local server with no model selected (#139); the composer never offers Send then, and this is its backstop.
    public static let needsModelReason = "Choose a model for this local server in Settings › AI."
    public static let chatFullReason = "This chat is full. Start a new chat or remove queued requests."
    /// A steer or answer a stop caught before it went out comes back with this (#112).
    public static let stoppedBeforeSentReason = "Stopped before this went out, so nothing was sent. Send it again."
    /// An answer to a question that is no longer open (#112).
    public static let questionClosedReason = "This question is no longer open, so nothing was sent."
    /// A request or answer whose connector check failed comes back with this in the quote (#112).
    public static let checkFailedReason = "The agent couldn't take this, so nothing was sent. Send it again."
    /// An answer sent while the thread needs spending approval comes back with this (#112).
    public static let answerAfterApprovalReason = "Answer the key approval first, then send this again."
    public static let markCutReason = "The marked frame was cut. Mark it again."
    public static let staleBuildReason = "The project kept changing while this request was prepared, so nothing was sent. Try again."

    /// A request the project kept changing under, even after the last allowed rebuild: it is refused, never sent stale (#112).
    struct StaleBuild: Error { let carriesMarks: Bool }
    public static let staleResumeReason = "This request is no longer in the chat history, so it can't resume. Send it again to start over."

    /// Rows history retention must keep whole: a resume's row from the moment Resume is accepted until its run ends,
    /// and every running turn's row. Every save of this thread passes them, the app's edits included.
    public var pinnedTurnIDs: Set<String> {
        Set(resumingRuns.values.map(\.run.turn.id)).union(activeRuns.values.map(\.run.turn.id))
    }

    /// A request refused after `send` returned, as when its preflight can't save it while it waits. The app quotes it
    /// with its reason and its own Edit and Dismiss; it never shares a status with other turns, and no request is both
    /// refused here and kept as a saved row. `key` names the request for as long as the app shows it (an answer by its
    /// question, so a newer answer replaces it), and `sequence` is the order the chat accepted it in. For an answer,
    /// `questionTurnID` and `question` name the question it answered, so the app can send it again as a request that
    /// carries the question once the question has ended (#112).
    public struct RefusedRequest: Equatable, Sendable {
        public let request: AgentTurn.Request
        public let reason: String
        public let key: String
        public let sequence: UInt64
        public let questionTurnID: String?
        public let question: String?
        /// The saved queued row this request came from, if any, so a reload that brings that row back can keep one copy.
        public let sourceTurnID: String?

        public init(request: AgentTurn.Request, reason: String, key: String, sequence: UInt64, questionTurnID: String? = nil,
                    question: String? = nil, sourceTurnID: String? = nil) {
            self.request = request
            self.reason = reason
            self.key = key
            self.sequence = sequence
            self.questionTurnID = questionTurnID
            self.question = question
            self.sourceTurnID = sourceTurnID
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

    /// The key the app shows an unsent answer to `turnID`'s question under.
    public static func answerKey(_ turnID: String, ordinal: Int) -> String { "answer-\(turnID)-\(ordinal)" }

    /// The requests refused since the last call, in the order the chat accepted them.
    public func takeRefusedRequests() -> [RefusedRequest] {
        defer { refusedRequests.removeAll() }
        return refusedRequests.enumerated().sorted { ($0.element.sequence, $0.offset) < ($1.element.sequence, $1.offset) }.map(\.element)
    }

    private func refuse(_ request: AgentTurn.Request, reason: String, key: String? = nil, questionTurnID: String? = nil,
                        question: String? = nil, sourceTurnID: String? = nil) {
        let sequence = request.acceptance ?? nextSequence()
        refusedRequests.append(.init(request: request, reason: reason, key: key ?? "request-\(sequence)", sequence: sequence,
                                     questionTurnID: questionTurnID, question: question, sourceTurnID: sourceTurnID))
    }

    /// Saves a queued row for a request waiting in the queue. False means the chat can't hold it.
    private func persistQueuedRequest(_ requestID: String) -> Bool {
        guard let pending = pendingRequests[requestID] else { return false }
        if pending.turnID != nil { return true }
        let turnID = allocateTurnID()
        let queuedTurn = AgentTurn(id: turnID, createdAt: now(), request: pending.request,
                                   connector: connector.id.rawValue, model: model, state: .queued)
        // The file keeps the queue's order (#112): the row goes before the saved row of the next request queued after it.
        let later = scheduler.queued.drop { $0.id != requestID }.dropFirst()
        let before = later.lazy.compactMap { self.pendingRequests[$0.id]?.turnID }.first
        guard (try? save(queuedTurn, queuedBefore: before)) != nil else { return false }
        pendingRequests[requestID] = (pending.request, turnID)
        return true
    }

    /// The gate's one settle (#112), for an entry the gate refused before it was admitted. An answer ends its question and
    /// comes back in the quote. A resume (Continue or an approval resume) leaves its turn stopped. A request Stop caught goes
    /// back to the held queue at its arrival place, saved behind Run on, or into the quote with the stopped-before-sent
    /// reason when the chat can't hold it; one Run on released after that Stop starts again at once instead. A request its
    /// caller cancelled is dropped with its saved row. Returns what starts in its place.
    private func settleGated(_ id: String, byStop: Bool) -> [AgentChatScheduler.Entry] {
        if let answering = resumingRuns[id], answering.answeredQuestion != nil { return endAnswering(answering, id: id) }
        if resumingRuns.removeValue(forKey: id) != nil { return releaseSlot(id) }
        guard pendingRequests[id] != nil else { return releaseSlot(id) }
        guard byStop else {
            let next = releaseSlot(id)
            if let pending = pendingRequests.removeValue(forKey: id), let turnID = pending.turnID { removePersistedQueuedTurn(turnID) }
            return next
        }
        let released = entryEpochs[id] == stopEpoch
        scheduler.requeueFront(id: id)
        if !released { awaitingResume = true }
        let started = released ? scheduler.schedule() : []
        if !started.contains(where: { $0.id == id }) && !persistQueuedRequest(id) {
            _ = scheduler.removeQueuedWithoutScheduling(id: id)
            if let pending = pendingRequests.removeValue(forKey: id) { refuse(pending.request, reason: Self.stoppedBeforeSentReason, sourceTurnID: pending.turnID) }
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
        for entry in scheduler.queued where entry.isResume && resumingRuns[entry.id]?.answeredQuestion == nil {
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
        case checking, promoted, running, resuming, paused, approvalStopped, resumable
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
        case .paused: return Set(pausedRuns.values.map(\.run.turn.id))
        case .approvalStopped: return Set(approvalStoppedRuns.map(\.run.turn.id))
        case .resumable: return Set([resumableRun?.run.turn.id].compactMap { $0 })
        }
    }

    /// The reload owner's single live set (#112): every turn the session still owns in a started state.
    public var liveTurnIDs: Set<String> {
        StartedState.allCases.reduce(into: Set<String>()) { $0.formUnion(liveTurnIDs(in: $1)) }
    }

    /// An explicit document reload (File › Revert, #112), its one owner.
    ///
    /// Invariant: after a reload, every request the session still owns (`liveTurnIDs`, every started state) keeps its live
    /// row exactly once; the not-started queue is in the file's order; and no request is sent twice.
    ///
    /// The live rows are recorded again into the reloaded file, which gets the chat thread back if it had none, so a live
    /// question stays answerable; a live row the file can't take ends its owner instead of leaving it without a row. Queued
    /// requests haven't started, so they aren't live: the queue is rebuilt from the file's queued rows in file order,
    /// reusing a waiting request's own payload when its row matches, then any request that was waiting unheld and that the
    /// file doesn't have, in its current order (a held set is replaced by the file's). Restored rows take acceptance
    /// numbers in that order. The rebuilt queue waits behind Run on.
    public func reloadProject(_ live: Project) {
        guard live.id == project.id else { return }
        let liveIDs = liveTurnIDs
        let held = scheduler.holdsPromotion
        let liveThread = project.agentThread
        let liveRows = (liveThread?.turns ?? []).filter { liveIDs.contains($0.id) }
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
        var current: [String] = []
        for entry in scheduler.queued where !entry.isResume {
            guard scheduler.removeQueuedWithoutScheduling(id: entry.id), let pending = pendingRequests[entry.id] else { continue }
            if let turnID = pending.turnID { waiting[turnID] = entry.id }
            current.append(entry.id)
        }
        var order: [String] = []
        var fileRows: Set<String> = []
        for turn in (project.agentThread?.turns ?? []) where turn.state == .queued && !liveIDs.contains(turn.id) {
            let requestID = waiting.removeValue(forKey: turn.id) ?? turn.id
            pendingRequests[requestID] = (pendingRequests[requestID]?.request ?? turn.request, turn.id)
            order.append(requestID)
            fileRows.insert(turn.id)
        }
        // The file wins (#112): a row it brings back as held replaces a refusal of that same saved row not yet handed back,
        // so the request is never both quoted and runnable. Matched by the row's ID, never by text.
        refusedRequests.removeAll { $0.sourceTurnID.map(fileRows.contains) == true }
        // A request that was waiting unheld and that the file doesn't have keeps its place after the file's rows, saved
        // again; a held one the file dropped leaves with it, since the file's held set replaces the old one.
        for requestID in current where !order.contains(requestID) {
            guard let pending = pendingRequests[requestID] else { continue }
            if held { pendingRequests.removeValue(forKey: requestID); continue }
            pendingRequests[requestID] = (pending.request, nil)
            order.append(requestID)
        }
        for requestID in order {
            guard var pending = pendingRequests[requestID] else { continue }
            // Every waiting request takes a fresh acceptance number in the rebuilt order, a reused payload included (G7).
            pending.request.acceptance = nextSequence()
            pendingRequests[requestID] = pending
            entryEpochs[requestID] = stopEpoch
            let scope = AgentChatScope.resolve(request: pending.request, in: project, defaultClipID: openClipID)
            scheduler.enqueueWithoutScheduling(.init(id: requestID, scope: scope))
            if pending.turnID == nil, !persistQueuedRequest(requestID) {
                _ = scheduler.removeQueuedWithoutScheduling(id: requestID)
                pendingRequests.removeValue(forKey: requestID)
                refuse(pending.request, reason: Self.chatFullReason, sourceTurnID: pending.turnID)
            }
        }
        awaitingResume = !scheduler.queued.isEmpty
        finishIdleIfNeeded()
        refreshStatusAndNotify()
    }

    /// A live row the reloaded file can't take: its owner ends rather than run on without a row (#112).
    private func endOwner(ofTurn turnID: String) {
        approvalStoppedRuns.removeAll { $0.run.turn.id == turnID }
        if resumableRun?.run.turn.id == turnID { resumableRun = nil }
        stop(turnID: turnID)
    }

    /// Returns the reason when the request is refused inline and nothing was queued or sent. `startsNewTurn` (an edit sent
    /// from Notes) never answers a waiting question: it is its own request, like a skill. `onAccepted` runs once the
    /// request is admitted, queued or started.
    @discardableResult
    public func send(_ request: AgentTurn.Request, startsNewTurn: Bool = false, onAccepted: () -> Void = {}) async -> String? {
        // A cancelled caller never enqueues. Cancellation can arrive from another thread at any moment, even without
        // a suspension, so this is checked again right before admitting the request and once more after launch.
        guard !Task.isCancelled else { return nil }
        let shouldWait = !isRunning
        var stamped = accepted(request)
        stamped.aim = stamped.aim ?? .clip(openClipID)
        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)

        if !startsNewTurn, stamped.skill == nil, stamped.styleKit == nil, let paused = matchingPausedQuestion(for: scope) {
            return await answer(turnID: paused.run.turn.id, answer: stamped, onAccepted: onAccepted)
        }

        // Cancellation can arrive from another thread while the scope resolves: check again before admitting it.
        guard !Task.isCancelled else { return nil }
        // The idle → busy edge reads the provider; a send while the queue is held is saved without it (#112).
        if approvalNeeded == nil && !awaitingResume, let refusal = admitBinding() { return refusal }
        let requestID = allocateRequestID()
        pendingRequests[requestID] = (stamped, nil)
        entryEpochs[requestID] = stopEpoch
        let entry = AgentChatScheduler.Entry(id: requestID, scope: scope)
        let started: [AgentChatScheduler.Entry]
        if approvalNeeded != nil || awaitingResume {
            // Nothing new starts while the thread needs spending approval or the saved queue waits for Run on.
            scheduler.enqueueWithoutScheduling(entry)
            started = []
        } else {
            started = scheduler.enqueue(entry)
        }
        if !started.contains(where: { $0.id == requestID }) && !persistQueuedRequest(requestID) {
            // Never keep a queued request that would vanish on close: refuse it before anything is sent.
            _ = scheduler.removeQueuedWithoutScheduling(id: requestID)
            pendingRequests.removeValue(forKey: requestID)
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
            // run before this main-actor code returns, so it stops before anything is sent.
            if !removeQueued(id: requestID) { stopEntry(id: requestID) }
        }
        return nil
    }

    /// Ollama and LM Studio have no default model: chat with one needs a selected model, whatever the server reports.
    public static func needsModel(_ id: ConnectorID, model: String) -> Bool {
        id.isLocalServer && model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `send` with the whole refusal (#112): when the chat took the request as the answer to an open question, a returned
    /// refusal names that question, so the app keeps it an answer.
    public func submit(_ request: AgentTurn.Request, startsNewTurn: Bool = false, onAccepted: () -> Void = {}) async -> Refusal? {
        guard !Task.isCancelled else { return nil }
        var probe = request
        probe.aim = probe.aim ?? .clip(openClipID)
        let scope = AgentChatScope.resolve(request: probe, in: project, defaultClipID: openClipID)
        if !startsNewTurn, probe.skill == nil, probe.styleKit == nil, let paused = matchingPausedQuestion(for: scope) {
            var stamped = accepted(request)
            stamped.aim = probe.aim
            return await submitAnswer(turnID: paused.run.turn.id, answer: stamped, onAccepted: onAccepted)
        }
        return await send(request, startsNewTurn: startsNewTurn, onAccepted: onAccepted).map { Refusal(reason: $0, answer: nil) }
    }

    /// `steer` with the whole refusal (#112); a steer with no running turn to steer is sent, possibly as an answer.
    public func submitSteer(_ request: AgentTurn.Request, onAccepted: () -> Void = {}) async -> Refusal? {
        guard !Task.isCancelled else { return nil }
        var stamped = request
        if stamped.aim == nil, let open = openClipID { stamped.aim = .clip(open) }
        if steeringTarget(for: AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)) != nil {
            return await steer(request, onAccepted: onAccepted).map { Refusal(reason: $0, answer: nil) }
        }
        return await submit(request, onAccepted: onAccepted)
    }

    /// `answer` with the whole refusal (#112): it names the question while that question is open.
    public func submitAnswer(turnID: String, answer: AgentTurn.Request, onAccepted: () -> Void = {}) async -> Refusal? {
        let identity = pausedRuns.values.first(where: { $0.run.turn.id == turnID && $0.pendingQuestion != nil })
            .map { answerIdentity($0, question: $0.pendingQuestion) }
        return await self.answer(turnID: turnID, answer: answer, onAccepted: onAccepted).map { Refusal(reason: $0, answer: identity) }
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
            target.pendingSteering.append(accepted(request))
            onAccepted()
            return nil
        }
        return await send(request, onAccepted: onAccepted)
    }

    /// Whether a request that is running, checking or waiting on a question could still publish over this change's clips: the
    /// change card acts on any other change while other clips' turns run (#110 under #112).
    public func mayPublishOver(turnID: String, changeID: String) -> Bool {
        let scope = AgentChatScope.resolve(request: .init(text: "", aim: .change(turnID, change: changeID)), in: project)
        return (scheduler.running + scheduler.paused).contains { $0.scope.overlaps(scope) }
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
        if let pending = pendingRequests.removeValue(forKey: id), let turnID = pending.turnID {
            removePersistedQueuedTurn(turnID)
        }
        // A removed resume leaves its turn an ordinary stopped row (#112).
        resumingRuns.removeValue(forKey: id)
        entryEpochs.removeValue(forKey: id)
        endHoldIfNoVisibleRows()
        clearApprovalIfIdle()
        launch(started + scheduler.schedule())
        refreshStatusAndNotify()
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
        let started = scheduler.schedule()
        launch(started)
        refreshStatusAndNotify()
        return nil
    }

    /// The composer's Stop (#112): one press reaches idle. Running and checking requests stop, open questions end, and
    /// queued requests stay saved behind the queue header's Run on, so nothing more goes to the agent. A Stop with nothing
    /// busy does nothing.
    ///
    /// Every owner transition happens in one step before anything notifies: the stop epoch moves on (so the gate refuses
    /// everything authorized before it, wherever it is between owners), the queue's hold is set, every run is marked
    /// stopping and every check is caught. Then the stopped questions' rows are saved, and the chat notifies once.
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
        let ended = pausedRuns.values.sorted(by: { $0.run.requestID < $1.run.requestID }).compactMap(endPaused)
        for row in ended { _ = try? save(row) }
        clearApprovalIfIdle()
        refreshStatusAndNotify()
        finishIdleIfNeeded()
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
        pausedRuns.removeAll()
        resumingRuns.removeAll()
        resumableRun = nil
        approvalStoppedRuns.removeAll()
        pendingRequests.removeAll()
        stopHeldIDs.removeAll()
        entryEpochs.removeAll()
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
            refreshStatusAndNotify()
            return
        }
        if let paused = pausedRuns.values.first(where: { $0.run.turn.id == turnID }) { stopPaused(paused) }
    }

    /// Ends a turn paused on its question: it stops, keeps its transcript, and frees its slot for the next request.
    private func stopPaused(_ paused: LiveRun) {
        let row = endPaused(paused)
        clearApprovalIfIdle()
        let started = scheduler.schedule()
        if let row { _ = try? save(row) }
        // Each follower passes the gate at launch, so a Stop from the save above holds it.
        launch(started)
        refreshStatusAndNotify()
        finishIdleIfNeeded()
    }

    /// A paused question's owner transition, with no save or notification (#112): the question ends, its answer and steers
    /// come back in the quote, and its slot is freed. Returns the stopped row for the caller to save afterwards.
    private func endPaused(_ paused: LiveRun) -> AgentTurn? {
        pausedRuns.removeValue(forKey: paused.run.requestID)
        let question = paused.pendingQuestion ?? paused.answeredQuestion
        paused.pendingQuestion = nil
        paused.answeredQuestion = nil
        handBackAnswer(paused, reason: Self.stoppedBeforeSentReason, question: question)
        handBackSteers(paused)
        scheduler.stopWithoutScheduling(id: paused.run.requestID)
        lastTerminalStatus = .stopped
        guard var current = project.agentThread?.turns.first(where: { $0.id == paused.run.turn.id }), current.state == .running
        else { return nil }
        current.state = .stopped
        return current
    }

    /// Answers an open question. Returns the reason when the answer is refused and nothing was sent; nil once it is accepted
    /// and sent (#112). While the thread needs spending approval it is refused, so it comes back to the composer.
    @discardableResult
    /// `onAccepted` runs once the answer is taken, before its check can hand anything back (#112).
    public func answer(turnID: String, answer: AgentTurn.Request, onAccepted: () -> Void = {}) async -> String? {
        // A cancelled caller leaves the question open and sends nothing.
        guard !Task.isCancelled else { return nil }
        guard let paused = pausedRuns.values.first(where: { $0.run.turn.id == turnID && $0.pendingQuestion != nil }),
              let current = project.agentThread?.turns.first(where: { $0.id == turnID }) else { return Self.questionClosedReason }
        paused.run.turn = current
        // The thread needs spending approval: nothing is sent, and the answer comes back to the composer (#112).
        if approvalNeeded != nil { return Self.answerAfterApprovalReason }
        let shouldWait = !isRunning
        pausedRuns.removeValue(forKey: paused.run.requestID)
        paused.answeredQuestion = paused.pendingQuestion
        paused.pendingQuestion = nil
        paused.pendingAnswer = accepted(answer)
        // The paused turn kept its slot, so the answer resumes at once and never queues. Its resume and check are
        // registered before anyone hears of the acceptance, so a Stop from `onAccepted` finds and settles them (#112).
        guard let resumed = scheduler.resume(id: paused.run.requestID) else { onAccepted(); return nil }
        entryEpochs[resumed.id] = stopEpoch
        resumingRuns[resumed.id] = paused
        launch([resumed])
        onAccepted()
        refreshStatusAndNotify()
        if shouldWait {
            await waitForEntry(requestID: resumed.id, scope: resumed.scope)
        } else if Task.isCancelled {
            // As with a parallel send: its launched task can't run before this main-actor code returns.
            stopEntry(id: resumed.id)
        }
        return nil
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
            if resumableRun === live { resumableRun = nil }
            guard let current = project.agentThread?.turns.first(where: { $0.id == live.run.turn.id }) else {
                refuse(live.run.turn.request, reason: Self.staleResumeReason)
                continue
            }
            live.run.turn = current
            resumes.append(live)
        }
        for live in resumes.reversed() {
            resumingRuns[live.run.requestID] = live
            entryEpochs[live.run.requestID] = stopEpoch
            scheduler.enqueueFrontWithoutScheduling(.init(id: live.run.requestID, scope: live.run.scope, isResume: true))
        }
    }

    public func resume(with answer: AgentTurn.Request? = nil) async {
        if let paused = openQuestions.first {
            guard let answer else { return }
            await self.answer(turnID: paused.turnID, answer: answer)
            return
        }
        guard !isRunning, let live = resumableRun else { return }
        if approvalNeeded != nil {
            // Nothing starts while the thread needs spending approval: the banner stays and the turn stays resumable.
            refreshStatusAndNotify()
            return
        }
        if let refusal = admitBinding() {
            // The agent the creator now has can't start: the turn stays resumable and the reason shows.
            lastTerminalStatus = .unavailable(.unavailable(reason: refusal))
            refreshStatusAndNotify()
            return
        }
        guard let current = project.agentThread?.turns.first(where: { $0.id == live.run.turn.id }) else {
            // Its row left the history: the Resume is stale, and nothing is saved or put back.
            resumableRun = nil
            approvalStoppedRuns.removeAll { $0 === live }
            refuse(live.run.turn.request, reason: Self.staleResumeReason)
            refreshStatusAndNotify()
            // A Continue that admitted a binding and then found nothing to start leaves no pin behind (#112).
            finishIdleIfNeeded()
            return
        }
        if case .question = status, answer == nil {
            finishIdleIfNeeded()
            return
        }
        resumableRun = nil
        approvalStoppedRuns.removeAll { $0 === live }
        live.run.turn = current
        if let answer { live.pendingSteering.append(answer) }
        await resume(live: live)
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
            refreshStatusAndNotify()
        }
    }

    private func waitForEntry(requestID: String, scope: AgentChatScope) async {
        if Task.isCancelled {
            stopEntry(id: requestID)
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
                self.stopEntry(id: requestID)
                self.finishIdleIfNeeded()
            }
        }
    }

    private func resume(live: LiveRun) async {
        let entry = AgentChatScheduler.Entry(id: live.run.requestID, scope: live.run.scope, isResume: true)
        resumingRuns[entry.id] = live
        entryEpochs[entry.id] = stopEpoch
        let started = scheduler.enqueueFront(entry)
        launch(started)
        refreshStatusAndNotify()
        if started.contains(where: { $0.id == entry.id }) {
            await waitForEntry(requestID: entry.id, scope: entry.scope)
        }
    }

    private func matchingPausedQuestion(for scope: AgentChatScope) -> LiveRun? {
        for entry in scheduler.paused {
            if let paused = pausedRuns[entry.id], paused.pendingQuestion != nil, paused.run.scope == scope { return paused }
        }
        return nil
    }

    private func steeringTarget(for scope: AgentChatScope) -> LiveRun? {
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
    /// before it starts, is admitted, reaches the connector, pauses on a question, is recorded for approval or becomes a new
    /// request; and a run stopped on its own row (or by its caller's cancellation) does none of these either. It is asked
    /// at exactly these points, each after any save or notification there has returned:
    /// - `launch`, for every promotion (a follower's own epoch, never the finishing run's flag);
    /// - `runEntry`, after the check and before admission;
    /// - `sendWithThoughts`, right before the connector;
    /// - the finalizer, before it registers a pause, records an approval stop, or turns each steer into a request.
    /// Continue's resumable record isn't gated: Continue is the creator's own later action. Every notifying save happens
    /// after its owner's transition (notify last), so a Stop from inside one finds the work where the gate sees it.
    private func passesGate(_ epoch: UInt64?, live: LiveRun? = nil) -> Bool {
        epoch == stopEpoch && live?.stopping != true
    }

    func isStopped(_ run: Run) -> Bool {
        if let live = activeRuns[run.requestID] { return live.stopping }
        return false
    }

    private func allocateRequestID() -> String {
        nextRequestOrdinal += 1
        return "q\(nextRequestOrdinal)"
    }

    private func allocateTurnID() -> String {
        let existingMax = (project.agentThread?.turns ?? []).compactMap { Int($0.id.dropFirst()) }.max() ?? 0
        nextTurnOrdinal = max(nextTurnOrdinal, existingMax) + 1
        return "t\(nextTurnOrdinal)"
    }

    private func launch(_ entries: [AgentChatScheduler.Entry]) {
        var settled: [AgentChatScheduler.Entry] = []
        for entry in entries where scheduler.running.contains(where: { $0.id == entry.id }) {
            // The gate's first point (#112): a promotion authorized before the last Stop never starts. It settles instead.
            guard passesGate(entryEpochs[entry.id]) else {
                settled += settleGated(entry.id, byStop: true)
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

    private func runEntry(_ entry: AgentChatScheduler.Entry) async {
        let blocker = heldBlocker(await preflight())
        let wasStopping = preflightStoppingIDs.remove(entry.id) != nil
        let heldByStop = stopHeldIDs.remove(entry.id) != nil
        preflightingIDs.remove(entry.id)
        let runningTask = preflightTasks.removeValue(forKey: entry.id)

        // The gate's second point (#112): after the check and before admission. Stop, the caller's cancellation, or a Stop
        // that came after the action that authorized it settle the entry in the one settle.
        if wasStopping || Task.isCancelled || !passesGate(entryEpochs[entry.id]) {
            let byStop = heldByStop || entryEpochs[entry.id] != stopEpoch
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
                if let answering = resumingRuns[entry.id], answering.answeredQuestion != nil {
                    // An answer goes back to its open question, in the slot it kept, and the answer comes back.
                    reopenQuestion(answering, id: entry.id, reason: Self.answerAfterApprovalReason)
                } else if let resuming = resumingRuns.removeValue(forKey: entry.id) {
                    // A Resume stays stopped and resumable, as main does, and Allow resumes it.
                    scheduler.stopWithoutScheduling(id: entry.id)
                    approvalStoppedRuns.append(resuming)
                    resumableRun = resuming
                } else {
                    scheduler.requeueFront(id: entry.id)
                    if !persistQueuedRequest(entry.id) {
                        // The chat can't hold it while it waits; drop it rather than keep it only in memory, and refuse it
                        // on its own line so another turn's status can't hide the reason.
                        _ = scheduler.removeQueuedWithoutScheduling(id: entry.id)
                        if let dropped = pendingRequests.removeValue(forKey: entry.id) { refuse(dropped.request, reason: Self.chatFullReason, sourceTurnID: dropped.turnID) }
                    }
                }
                clearApprovalIfIdle()
                nextEntries = scheduler.schedule()
            } else if let answering = resumingRuns[entry.id], answering.answeredQuestion != nil {
                // The answer's check failed: the turn goes back to its open question and the answer comes back.
                reopenQuestion(answering, id: entry.id, reason: Self.checkFailedReason)
            } else {
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = scheduler.stop(id: entry.id)
                } else {
                    scheduler.stopWithoutScheduling(id: entry.id)
                }
                if let pending = pendingRequests.removeValue(forKey: entry.id) {
                    // A request whose check failed comes back in the quote, never consumed (#112).
                    refuse(pending.request, reason: Self.checkFailedReason, sourceTurnID: pending.turnID)
                    if let turnID = pending.turnID { removePersistedQueuedTurn(turnID) }
                }
                if let resuming = resumingRuns.removeValue(forKey: entry.id) {
                    // A Resume whose check failed stays stopped where it was; Resume tries it again.
                    resumableRun = resuming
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

        let live: LiveRun
        if let resuming = resumingRuns.removeValue(forKey: entry.id) {
            guard let thread = project.agentThread,
                  let index = thread.turns.firstIndex(where: { $0.id == resuming.run.turn.id }) else {
                // Its row left the history before the Resume could start: refuse the stale Resume. Nothing is saved, so no
                // old row or bought event comes back.
                let nextEntries: [AgentChatScheduler.Entry]
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = scheduler.stop(id: entry.id)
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
            let fits = admitResume(stamped)
            resumingRuns.removeValue(forKey: entry.id)
            guard fits, let saved = project.agentThread?.turns.first(where: { $0.id == stamped.id }) else {
                let nextEntries: [AgentChatScheduler.Entry]
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = scheduler.stop(id: entry.id)
                } else {
                    scheduler.stopWithoutScheduling(id: entry.id)
                    nextEntries = []
                }
                // An answer keeps its question's key and text (#112); a Continue hands back the request it resumed.
                if resuming.pendingAnswer != nil {
                    handBackAnswer(resuming, reason: Self.chatFullReason)
                } else {
                    refuse(resuming.run.turn.request, reason: Self.chatFullReason)
                }
                for steer in resuming.pendingSteering { refuseSteer(steer, from: resuming, reason: Self.chatFullReason) }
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
            // The answer goes out first, ahead of anything steered in meanwhile, and stays an answer until it does (#112).
            if let answer = resuming.pendingAnswer {
                resuming.inFlightAnswer = (answer.acceptance, answerIdentity(resuming, question: resuming.answeredQuestion))
                resuming.pendingSteering.insert(answer, at: 0)
            }
            resuming.pendingAnswer = nil
            resuming.answeredQuestion = nil
            live = resuming
        } else if let pending = pendingRequests.removeValue(forKey: entry.id) {
            let turnID = pending.turnID ?? allocateTurnID()
            let createdAt = pending.turnID.flatMap { id in project.agentThread?.turns.first(where: { $0.id == id })?.createdAt } ?? now()
            // A queued request re-checks its mark when it goes out, not when it was queued (ADR-R48).
            let request = outgoing(pending.request)
            let turn = AgentTurn(id: turnID, createdAt: createdAt, request: request,
                                 connector: connector.id.rawValue, model: model)
            // The running row is recorded without notifying; the chat hears of it once the run is its owner (#112).
            if !admit(turn) {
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
            let run = Run(requestID: entry.id, scope: entry.scope, turn: turn,
                          range: AgentAimBounds.resolveRange(request.aim, project: project))
            live = LiveRun(run: run, startedAt: now())
            live.task = runningTask
            live.unsentRequest = pending.request
            live.unsentSourceTurnID = pending.turnID
        } else {
            let nextEntries: [AgentChatScheduler.Entry]
            if approvalNeeded == nil && !awaitingResume {
                nextEntries = scheduler.stop(id: entry.id)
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
        var pausedOnQuestion: Question? = nil
        var resumable = false
        var waitsForApproval = false
        var toolDiscoveryFailed = false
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
            var stoppedRow: AgentTurn?
            if pausedOnQuestion != nil && !mayGoOn {
                // Stop landed while the question was being saved: it never opens, and the turn ends stopped. Its row is
                // saved after the owner transition below.
                if var current = project.agentThread?.turns.first(where: { $0.id == live.run.turn.id }), current.state == .running {
                    current.state = .stopped
                    stoppedRow = current
                }
                pausedOnQuestion = nil
                outcome = .stopped
            }
            if let question = pausedOnQuestion {
                live.questionOrdinal += 1
                live.pendingQuestion = question
                pausedRuns[live.run.requestID] = live
                lastTerminalStatus = .question(question)
                // It keeps its slot while the question is open, so nothing else starts here.
                scheduler.pause(id: live.run.requestID)
                refreshStatusAndNotify()
            } else {
                if resumable && !saveFailed {
                    // Allow never revives a turn stopped after the authorizing action; Continue stays the creator's.
                    if waitsForApproval && mayGoOn { approvalStoppedRuns.append(live) }
                    resumableRun = live
                }
                let undelivered = live.undispatched + live.pendingSteering
                live.pendingSteering.removeAll()
                live.undispatched.removeAll()
                // The finishing run leaves the scheduler before any steer's save can notify (#112).
                scheduler.stopWithoutScheduling(id: live.run.requestID)
                var droppedSteering: [AgentTurn.Request] = []
                if outcome == .stopped || !mayGoOn {
                    // A stop hands back every steer and answer it caught before they went out, in the quote (#112), even
                    // when it landed after the turn finished: nothing goes to the agent after Stop. A fresh request stopped
                    // before it ever reached the connector comes back too: its row ends stopped and empty.
                    if let unsent = live.unsentRequest {
                        refuse(unsent, reason: Self.stoppedBeforeSentReason, sourceTurnID: live.unsentSourceTurnID)
                    }
                    live.unsentRequest = nil
                    live.unsentSourceTurnID = nil
                    for req in undelivered { refuseSteer(req, from: live, reason: Self.stoppedBeforeSentReason) }
                } else {
                    var place = 0
                    for (index, req) in undelivered.enumerated() {
                        if let inFlight = live.inFlightAnswer, inFlight.acceptance == req.acceptance {
                            live.inFlightAnswer = nil
                            refuseAnswer(req, as: inFlight.identity, reason: Self.checkFailedReason)
                            continue
                        }
                        // The gate before each steer: a Stop from the previous steer's save sends the rest to the quote, and
                        // the steers already saved stay held rows behind Run on.
                        guard passesGate(live.epoch, live: live) else {
                            for rest in undelivered[index...] { refuseSteer(rest, from: live, reason: Self.stoppedBeforeSentReason) }
                            break
                        }
                        var stamped = req
                        stamped.aim = stamped.aim ?? live.run.turn.request.aim ?? .clip(openClipID)
                        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)
                        let reqID = allocateRequestID()
                        pendingRequests[reqID] = (stamped, nil)
                        // A steer turned into a request inherits its run's epoch.
                        entryEpochs[reqID] = live.epoch
                        scheduler.insertQueuedWithoutScheduling(.init(id: reqID, scope: scope), at: place)
                        if persistQueuedRequest(reqID) {
                            place += 1
                        } else {
                            _ = scheduler.removeQueuedWithoutScheduling(id: reqID)
                            pendingRequests.removeValue(forKey: reqID)
                            entryEpochs.removeValue(forKey: reqID)
                            droppedSteering.append(req)
                        }
                    }
                }
                // Steering the chat can't hold is refused on its own line, not in this turn's status.
                for req in droppedSteering { refuseSteer(req, from: live, reason: Self.chatFullReason) }
                // A turn its check stopped for spending approval shows as stopped; the banner asks for the approval.
                lastTerminalStatus = waitsForApproval ? .stopped : outcome
                if let stoppedRow { _ = try? save(stoppedRow) }
                let nextEntries = scheduler.schedule()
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
            while index < stepBudget || live.run.feedback != nil && live.run.didMatchRetry {
                if live.stopping || Task.isCancelled { break }
                let checked: Status? = index > 0 ? heldBlocker(await preflight()) : nil
                // Stop is checked again after the check's await: a turn the creator stopped meanwhile ends stopped and never
                // waits for approval (#112).
                if live.stopping || Task.isCancelled { break }
                if let blocker = checked {
                    if case .approvalRequired(let approval) = blocker {
                        // The thread needs spending approval: the turn stops at this step boundary, as main stops it, and
                        // Allow resumes it (#112).
                        awaitApproval(approval)
                        waitsForApproval = true
                    }
                    outcome = blocker
                    resumable = true
                    try finish(live, status: blocker)
                    return
                }
                do {
                    var runCopy = live.run
                    defer { live.run = runCopy }
                    try retarget(&runCopy)
                }
                let drained = live.pendingSteering
                let steers = drained.map(outgoing)
                live.pendingSteering.removeAll()
                live.undispatched += drained
                live.run.steering += steers
                live.run.outgoingMarks += steers.compactMap(\.aim).filter { $0.kind == .mark }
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
                        var marked = await newMarkImages(live)
                        guard !live.stopping, !Task.isCancelled else { break }
                        raw = try await complete(in: live) { try await self.checkedRequest(live, pictures: &marked) }
                    }
                    usage.append(raw.usage)
                    guard !live.stopping, !Task.isCancelled else { break }
                    reply = try AgentChatReply(raw, harness: harness)
                    badReply = false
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
                do {
                    var runCopy = live.run
                    defer { live.run = runCopy }
                    try retarget(&runCopy)
                }
                if let question = reply.question, !live.run.asked, mode != .claude {
                    live.run.asked = true
                    pausedOnQuestion = question
                    outcome = .question(question)
                    try finish(live, status: outcome)
                    return
                }
                guard reply.done else {
                    if harness { throw LLMError.invalidOutput(reason: "The \(harnessName) session did not finish its turn.") }
                    continue
                }
                if !harness, !live.pendingSteering.isEmpty, index < stepBudget { continue }
                let mismatch = AgentChatMatch.missing(in: reply.say, changes: live.run.turn.changes, revised: live.run.claims)
                if let mismatch, !harness, !live.run.didMatchRetry {
                    live.run.didMatchRetry = true
                    live.run.feedback = "Your summary mentions \(mismatch), but no \(mismatch) change was made. Fix it or correct the summary."
                    continue
                }
                next = reply.next
                // Prefer the explicitly checked clip, then this turn's own clip scope, then the open clip.
                let liveIDs = Set(project.edits.clips.map(\.id))
                let checkedClip = (live.run.checkedInput?.clipID).flatMap { liveIDs.contains($0) ? $0 : nil }
                let scopedClip = live.run.scope.clipID.flatMap { liveIDs.contains($0) ? $0 : nil }
                let openClip = [openClipID, project.edits.activeClipId].compactMap { $0 }.first { liveIDs.contains($0) }
                if let clip = checkedClip ?? scopedClip ?? openClip ?? project.edits.clips.first?.id {
                    let explicitTargets = live.run.checkedInput?.targets ?? []
                    let names = explicitTargets + TimelineCheck.namedPlatforms(in: live.run.turn.request.text)
                        .filter { !explicitTargets.contains($0) }
                    let input = CheckInput(project: project, clipID: clip, targets: names, turnID: live.run.turn.id)
                    if live.run.turn.check == nil || live.run.checkedInput != input {
                        let result = try? await check?(project, clip, names)
                        if live.stopping || Task.isCancelled { break }
                        live.run.turn.check = Self.readCheck(result
                            ?? HarnessTools.timelineCheck(project: project, clipID: clip, names: names, shared: shared, projectURL: projectURL))
                    }
                } else {
                    live.run.turn.check = nil
                }
                if let mismatch { appendCheck("Claude said it added \(mismatch), but nothing changed there.", to: &live.run.turn) }
                if let refusal = live.run.refusal { appendCheck("Couldn't make this change: \(refusal)", to: &live.run.turn) }
                if let learn = reply.learn { recordLearning(learn, turn: live.run.turn) }
                outcome = .finished
                try finish(live, status: .finished)
                return
            }
            if live.stopping || Task.isCancelled {
                outcome = .stopped
                try finish(live, status: .stopped)
            } else {
                outcome = .budget(stepBudget)
                resumable = true
                try finish(live, status: outcome)
            }
        } catch HarnessFailure.toolDiscovery where !live.stopping && !Task.isCancelled {
            toolDiscoveryFailed = true
            outcome = .failed("\(harnessName) couldn't connect to VoxClip's tools. Try again.")
            // Its reservation did nothing, so it goes; a row that holds anything keeps it and fails.
            settleUnsaved(live, stopped: false)
        } catch {
            outcome = live.stopping || Task.isCancelled ? .stopped : failure(error, turn: live.run.turn)
            resumable = outcome != .stopped
            do { try finish(live, status: outcome) }
            catch {
                saveFailed = true
                settleUnsaved(live, stopped: outcome == .stopped)
                outcome = .failed("Couldn't save the chat turn. The project and paid output are intact.")
            }
        }
    }

    private enum HarnessFailure: Error { case toolDiscovery }

    private final class HarnessState {
        var snapshot: Project
        var closed = false
        init(project: Project) { snapshot = project }
    }

    private func completeHarness(_ live: LiveRun) async throws -> RawCompletion {
        let pictures = await newMarkImages(live)
        let state = HarnessState(project: project)
        let projectID = project.id
        let tools = try HarnessTool.mcpDefinitions(shared: shared)
        let rpc = HarnessRPC(tools: tools, allowed: HarnessTool.allCases,
                             instructions: "Read the open VoxClip project. Only the creator can spend, export, or post.",
                             requireToolDiscovery: true) {
            @MainActor [weak self, weak live] tool, args in
            guard let self, let live, !state.closed, !live.stopping, self.project.id == projectID else {
                throw HarnessError.invalid("This chat request is no longer open.")
            }
            let call = AgentChatReply.Call(tool: tool.rawValue, args: args)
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
            let images = tool == .readFrames ? live.run.images.map { HarnessResult.Frame(requested: 0, actual: 0, jpeg: $0.data.base64EncodedString()) } : []
            return HarnessResult(output.aiObject ?? [:], images: images)
        }
        let host = try await HarnessHTTP.start(rpc: rpc)
        live.activeHarness = host
        defer {
            state.closed = true
            host.stop()
            live.activeHarness = nil
            live.harnessTask = nil
        }
        guard !live.stopping else { throw LLMError.cancelled }
        let task = Task {
            // Built inside the task that sends it, on the actor and with no suspension before it goes out: an edit queued
            // while the tools host started, or ahead of this task, is in the project it is built from (#112).
            var current = pictures
            self.recheckMarks(&live.run, pictures: &current)
            let aim = self.aimContext(live.run)
            var request = LLMRequest(feature: .agentChat, system: self.prompt.harnessSystem,
                instruction: self.prompt.harnessInstruction(turn: live.run.turn, thread: self.history(excluding: live.run.turn.id),
                                                            aim: aim, steering: live.run.steering.map(AgentChatPrompt.json),
                                                            reviewLevel: self.reviewLevel, claude: self.mode == .claude,
                                                            recordingNotes: self.notesBlock(live.run.turn.request, aim: aim),
                                                            projectKit: self.project.styleKit, learnings: self.learningsBlock(live.run.turn)),
                schemaName: "agent_turn", schema: self.prompt.harnessSchema, maxOutputTokens: 4096, effort: self.effort,
                timeout: .seconds(120), tag: "agent-chat-session-v1")
            request.agentChatKeyApproved = self.keyApproved
            request.harnessConnection = host.connection
            if !current.isEmpty { request.images = current.map(\.image) }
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
        // The gate's third point (#112).
        guard passesGate(live.epoch, live: live), !Task.isCancelled else { throw LLMError.cancelled }
        live.undispatched.removeAll()
        live.unsentRequest = nil
        live.inFlightAnswer = nil
        return try await connector.send(request, model: model)
    }

    private func failure(_ error: Error, turn: AgentTurn) -> Status {
        if let stale = error as? StaleBuild { return .failed(stale.carriesMarks ? Self.markCutReason : Self.staleBuildReason) }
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
        default: .failed("The chat step failed. The project and paid output are intact.")
        }
    }

    private var threadID: String { project.agentThread?.id ?? "agent-\(project.id)" }

    private func preflight() async -> Status? {
        guard [.claudeCode, .codex, .anthropic, .openai, .ollama, .lmstudio].contains(connector.id) else {
            return .unavailable(.unavailable(reason: "This connector isn't available for agent chat."))
        }
        let availability = await connector.status()
        guard availability == .ready else { return .unavailable(availability) }
        if connector.id.isLocalServer { return nil }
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

    /// A resume's stamped row, through the same bounded pass as a fresh turn's (#112).
    private func admitResume(_ turn: AgentTurn) -> Bool {
        guard let next = try? AgentTurns.resume(turn, in: project, pinned: pinnedTurnIDs) else { return false }
        project = next
        projectRevision &+= 1
        return true
    }

    /// The run ended without a saved terminal state (#112): its terminal save failed, or a CLI couldn't reach VoxClip's
    /// tools. The row falls back to its last saved checkpoint with a terminal state, or goes when it is an empty
    /// reservation, so no saved row is left running without a live run. Its paid events and changes stay.
    private func settleUnsaved(_ live: LiveRun, stopped: Bool) {
        guard let next = try? AgentTurns.settleUnsaved(project, turnId: live.run.turn.id, stopped: stopped, at: now(), pinned: pinnedTurnIDs),
              next != project else { return }
        project = next
        projectRevision &+= 1
        onChange?()
    }

    private func finish(_ live: LiveRun, status outcome: Status) throws {
        switch outcome {
        case .finished:
            live.run.turn.completedAt = now()
            live.run.turn.state = mode == .claude || live.run.turn.changes.isEmpty && live.run.turn.offers.isEmpty ? .kept : .pending
        case .question:
            live.run.turn.state = live.run.turn.changes.isEmpty ? .running : .pending
        case .failed, .modelUnavailable:
            live.run.turn.state = live.run.turn.changes.isEmpty ? .failed : .partial
        default:
            live.run.turn.state = .stopped
        }
        try save(live.run.turn)
    }

    @discardableResult
    func save(_ turn: AgentTurn, in candidate: Project? = nil, appliedProposal: Bool = false,
              queuedBefore: String? = nil, notify: Bool = true) throws -> Project? {
        var basis = candidate ?? project
        let thread = basis.agentThread ?? AgentThread(id: "agent-\(project.id)", mode: mode)
        var checkpoint = turn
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
        } else if let firstQuestion = openQuestions.first {
            computed = .question(firstQuestion.question)
        } else {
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
        live.activeStep = .init(ordinal: live.finishedSteps.count + 1, kind: kind,
                                labelKey: call.tool, targetClipID: target, startedAt: now())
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

    func retarget(_ run: inout Run, publish: Bool = true) throws {
        let pending = activeRuns[run.requestID]?.pendingSteering ?? run.pendingSteering
        guard let steered = pending.reversed().compactMap(\.aim).first else { return }
        let aim = sendable(steered)
        guard aim != run.turn.request.aim else { return }
        run.turn.request.aim = aim
        run.range = AgentAimBounds.resolveRange(aim, project: project)
        if publish { try save(run.turn) }
    }

    /// A mark goes out at its source frame's place on the clip clock; a mark whose frame was cut goes out as the clip aim,
    /// with no image or coordinates (ADR-R48).
    private func sendable(_ aim: AgentAim) -> AgentAim {
        guard aim.kind == .mark else { return aim }
        return aim.resolvingMark(in: project) ?? .clip(aim.clipId)
    }

    /// A queued message or steer re-checks its mark when it goes out, not when it was queued: a mark whose frame was cut
    /// meanwhile goes as the clip aim, with no image or coordinates, and the composer says so.
    private func outgoing(_ request: AgentTurn.Request) -> AgentTurn.Request {
        guard let aim = request.aim, aim.kind == .mark else { return request }
        var request = request
        request.aim = sendable(aim)
        if request.aim?.kind != .mark { onMarkCut?() }
        return request
    }

    private func aimContext(_ run: Run) -> JSONValue {
        run.range?.context ?? AgentAimContext.build(run.turn.request.aim ?? .clip(run.scope.clipID ?? openClipID), project: project)
    }

    /// Every request checks the run's marks again as it goes out, retries included: the turn's own, each steer's and each
    /// picture's. A mark whose frame was cut since goes as its clip aim, with no picture or coordinates, and the composer
    /// says so (ADR-R48).
    private func recheckMarks(_ run: inout Run, pictures: inout [(aim: AgentAim, image: LLMImage)]) {
        var cut = false
        func recheck(_ aim: inout AgentAim?) {
            guard let mark = aim, mark.kind == .mark else { return }
            aim = sendable(mark)
            if aim?.kind != .mark { cut = true }
        }
        recheck(&run.turn.request.aim)
        for index in run.steering.indices { recheck(&run.steering[index].aim) }
        let kept = pictures.filter { sendable($0.aim).kind == .mark }
        if kept.count != pictures.count { cut = true; pictures = kept }
        if cut { onMarkCut?() }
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
    /// carries the mark's time and coordinates; marks past the cap go that way and the composer says so.
    /// Takes the run's live record, not an `inout Run`: a Stop can read the run while a marked frame is decoded.
    private func newMarkImages(_ live: LiveRun) async -> [(aim: AgentAim, image: LLMImage)] {
        var marks: [AgentAim] = []
        for aim in live.run.outgoingMarks
        where !live.run.sentMarks.contains(where: { aim.isSameMark($0) }) && !marks.contains(where: { aim.isSameMark($0) }) {
            marks.append(aim)
        }
        live.run.outgoingMarks = []
        guard !marks.isEmpty else { return [] }
        var images: [(aim: AgentAim, image: LLMImage)] = []
        for aim in marks.prefix(Self.maxMarkPictures) where sendable(aim).kind == .mark {
            if let image = await markImage(aim, in: live) { images.append((aim, image)) }
        }
        // Only a mark whose picture goes out counts as sent: one past the cap sends its picture when it is steered again.
        live.run.sentMarks += images.map(\.aim)
        if marks.count > Self.maxMarkPictures { onPicturesCapped?() }
        return images
    }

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

    /// Builds the step's request with its marks, pictures and steering checked against the live project. Building reads
    /// the project across suspensions, so an edit made meanwhile (a cut marked frame) builds it again from the edited
    /// project; it goes out only as built from the revision it was checked against.
    private func checkedRequest(_ live: LiveRun, pictures: inout [(aim: AgentAim, image: LLMImage)]) async throws -> LLMRequest {
        var request: LLMRequest
        var attempts: [AgentStaleBuild.Attempt] = []
        // Whether it went to build with a mark: a recheck can drop a mark whose frame was cut.
        let carriesMarks: Bool = !pictures.isEmpty || !live.run.outgoingMarks.isEmpty || !live.run.sentMarks.isEmpty
        building: while true {
            let revision = projectRevision
            recheckMarks(&live.run, pictures: &pictures)
            request = await makeRequest(live.run)
            attempts.append(.init(number: attempts.count + 1, before: revision, built: projectRevision))
            // The shared rule decides: a still build goes out, a change rebuilds, the last allowed change refuses (Q6).
            switch AgentStaleBuild.decide(attempts) {
            case .send: break building
            case .rebuild: continue building
            case .refuse: throw StaleBuild(carriesMarks: carriesMarks)
            }
        }
        if !pictures.isEmpty { request.images = pictures.map(\.image) }
        return request
    }

    private func makeRequest(_ run: Run) async -> LLMRequest {
        var message = run.turn.request
        if message.styleKit == nil { message.styleKit = project.styleKit }
        let projectDigest = await digest(for: run)
        let aim = aimContext(run)
        let instruction = prompt.instruction(digest: projectDigest, thread: history(excluding: run.turn.id),
                                             message: message, aim: aim, results: run.results,
                                             steering: run.steering.map(AgentChatPrompt.json), feedback: run.feedback, reviewLevel: reviewLevel, claude: mode == .claude,
                                             recordingNotes: notesBlock(run.turn.request, aim: aim), learnings: learningsBlock(run.turn))
        var request = LLMRequest(feature: .agentChat, system: prompt.system, instruction: instruction, schemaName: prompt.schemaName,
                                 schema: prompt.schema, maxOutputTokens: 4096, effort: effort, timeout: .seconds(120),
                                 tag: "agent-chat-v3", images: run.images)
        request.agentChatKeyApproved = keyApproved
        return request
    }
}
