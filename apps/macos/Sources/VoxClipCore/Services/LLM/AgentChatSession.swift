import Foundation

@MainActor public final class AgentChatSession {
    public struct Question: Sendable, Equatable {
        public let text: String
        public let answers: [String]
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

    /// Up next: answers waiting for spending approval in the slots they kept, then the queue (#112). Each can be removed.
    public var queuedRequests: [AgentChatActivity.QueuedTurn] {
        let approval: AgentChatActivity.QueuedTurn.Approval? = neededApproval == nil ? nil : approvalDeferred ? .notNow : .waiting
        let answers = scheduler.paused.compactMap { entry -> AgentChatActivity.QueuedTurn? in
            guard let paused = pausedRuns[entry.id], let answer = paused.pendingAnswer else { return nil }
            return .init(id: entry.id, request: answer, scope: entry.scope, placement: .upNext, approval: approval)
        }
        return answers + scheduler.queuedItems().compactMap { item in
            if let pending = pendingRequests[item.entry.id] {
                return AgentChatActivity.QueuedTurn(
                    id: item.entry.id,
                    request: pending.request,
                    scope: item.entry.scope,
                    placement: item.placement,
                    approval: approval
                )
            }
            if let resuming = resumingRuns[item.entry.id] {
                return AgentChatActivity.QueuedTurn(
                    id: item.entry.id,
                    request: resuming.pendingAnswer ?? resuming.run.turn.request,
                    scope: item.entry.scope,
                    placement: item.placement,
                    approval: approval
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
                draftAnswer: paused.draftAnswer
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
    public var context: Context
    public var onChange: (() -> Void)?
    public var saveProposal: ((Project) -> Project?)?
    /// The creator's learnings (#113). When set, each request carries the skills and recent decisions, and a valid
    /// `learn` offer on a finished turn is added here. Nil sends neither and drops every offer.
    public var learnings: LearningsStore?

    let shared: SharedResources
    let connector: any LLMConnector
    public var markedFrame: (@MainActor (AgentAim) async -> LLMImage?)?
    /// Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile; the
    /// composer then asks the creator to mark it again.
    public var onMarkCut: (@MainActor () -> Void)?
    /// Called when more marked messages go out in one request than it can carry pictures for; the rest go as their
    /// positions, and the composer says so.
    public var onPicturesCapped: (@MainActor () -> Void)?
    /// The most marked pictures one request carries (ADR-R48).
    public static let maxMarkPictures = 3
    private let model: String
    private let effort: Effort
    private let stepBudget: Int
    private let defaultMode: AgentThread.Mode
    private let estimatedUSD: ClosedRange<Decimal>?
    private var keyApprovedThreads: Set<String> = []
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
    private var preflightingIDs: Set<String> = []
    private var preflightStoppingIDs: Set<String> = []
    private var preflightTasks: [String: Task<Void, Never>] = [:]
    private var preflightingCount: Int { preflightingIDs.count }
    /// The thread's spending approval (#112): a check found metered billing on this unapproved thread. While it is set
    /// nothing new starts; every waiting request stays saved and resumes in queue order after Allow.
    private var approvalNeeded: AgentChatApproval? { didSet { syncPromotionHold() } }
    /// Not Now closed the banner. Nothing is dropped: each waiting row keeps its own Allow and ×.
    private var approvalDeferred = false

    /// Whether any request waits for the thread's approval: the queue, or an answer held in its turn's slot.
    private var hasApprovalWaiters: Bool { !scheduler.queued.isEmpty || pausedRuns.values.contains { $0.pendingAnswer != nil } }

    /// The approval the thread needs while requests wait for it (#112).
    public var neededApproval: AgentChatApproval? {
        guard let approvalNeeded, !keyApprovedThreads.contains(threadID), hasApprovalWaiters else { return nil }
        return approvalNeeded
    }

    /// The one inline approval banner, derived from state: the thread needs approval and the creator hasn't chosen Not Now.
    public var approvalBanner: AgentChatApproval? { approvalDeferred ? nil : neededApproval }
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
        /// An answer waiting to go out when the turn resumes (#112), and the question it answers, so a check that fails or
        /// is cancelled reopens that question with the answer back in it.
        var pendingAnswer: AgentTurn.Request?
        var answeredQuestion: Question?
        var draftAnswer: AgentTurn.Request?

        init(run: Run, startedAt: Date) {
            self.run = run
            self.startedAt = startedAt
        }
    }

    public init(project: Project, shared: SharedResources, connector: any LLMConnector, model: String,
                effort: Effort = .high, stepBudget: Int = 8, defaultMode: AgentThread.Mode = .propose,
                estimatedUSD: ClosedRange<Decimal>? = nil,
                context: Context = .init(), projectURL: URL? = nil,
                decodeFrames: (@Sendable (URL, [Double]) async throws -> [HarnessResult.Frame])? = nil,
                music: HarnessMusicLibrary? = nil,
                check: (@Sendable (Project, String, [String]) async throws -> JSONValue)? = nil,
                now: @Sendable @escaping () -> Date = { Date() },
                delay: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                agentWorkers: AgentChatWorkers = .init()) throws {
        self.project = project; self.shared = shared; self.connector = connector; self.model = model
        self.agentWorkers = agentWorkers
        self.scheduler = AgentChatScheduler(maxConcurrent: AgentChatScheduler.defaultMaxConcurrent)
        self.estimatedUSD = estimatedUSD
        self.effort = effort; self.stepBudget = max(1, stepBudget); self.defaultMode = defaultMode; self.context = context
        self.projectURL = projectURL; self.decodeFrames = decodeFrames
        self.music = music; self.check = check; self.delay = delay; self.now = now
        prompt = try AgentChatPrompt(shared: shared)
        restorePersistedQueuedTurns()
    }

    private func restorePersistedQueuedTurns() {
        let waiting = AgentTurns.waitingTurns(in: project)
        guard !waiting.isEmpty else { return }
        for turn in waiting {
            let scope = AgentChatScope.resolve(request: turn.request, in: project, defaultClipID: openClipID)
            if turn.state == .queued {
                pendingRequests[turn.id] = (turn.request, turn.id)
                scheduler.enqueueWithoutScheduling(.init(id: turn.id, scope: scope))
                continue
            }
            // A turn that waited for spending approval resumes from Up next, with its saved answer (#112).
            let requestID = allocateRequestID()
            let live = LiveRun(run: Run(requestID: requestID, scope: scope, turn: turn,
                                        range: AgentAimBounds.resolveRange(turn.request.aim, project: project)), startedAt: now())
            live.pendingAnswer = turn.continuation?.answer
            resumingRuns[requestID] = live
            scheduler.enqueueWithoutScheduling(.init(id: requestID, scope: scope, isResume: true))
        }
        awaitingResume = true
    }

    private func syncPromotionHold() {
        scheduler.holdsPromotion = approvalNeeded != nil || awaitingResume
    }

    /// A check found metered billing on this unapproved thread: nothing new starts until Allow (#112).
    private func awaitApproval(_ approval: AgentChatApproval) {
        if approvalNeeded == nil { approvalNeeded = approval }
    }

    /// Once nothing waits for approval, the banner and the hold go; the next request checks again.
    private func clearApprovalIfIdle() {
        guard approvalNeeded != nil, !hasApprovalWaiters else { return }
        approvalNeeded = nil
        approvalDeferred = false
    }

    /// Whether a check's approval blocker is already answered: Allow can land while the check runs.
    private func isAnswered(_ blocker: Status) -> Bool {
        if case .approvalRequired = blocker { return keyApprovedThreads.contains(threadID) }
        return false
    }

    /// Saves the turn's wait for spending approval in its row so it survives close and reopen (#112). False when the chat
    /// can't hold it.
    private func saveContinuation(_ live: LiveRun, answer: AgentTurn.Request?) -> Bool {
        let continuation = AgentTurn.Continuation(answer: answer)
        guard let next = try? AgentTurns.setContinuation(project, turnId: live.run.turn.id, continuation, pinned: pinnedTurnIDs) else {
            return false
        }
        live.run.turn.continuation = continuation
        if next != project {
            project = next
            projectRevision &+= 1
        }
        return true
    }

    /// Ends a turn that waited for spending approval: it stops, keeps its transcript and no longer holds its row (#112).
    private func endContinuation(_ live: LiveRun) {
        live.run.turn.continuation = nil
        live.pendingAnswer = nil
        guard let next = try? AgentTurns.removeWaiting(project, turnId: live.run.turn.id, pinned: pinnedTurnIDs),
              next != project else { return }
        project = next
        projectRevision &+= 1
    }

    /// A paused turn's answer waits in its row for spending approval, keeping the turn's slot (#112). When the chat can't
    /// hold it, the question stays open and the answer comes back on its own composer line.
    private func holdAnswer(_ answer: AgentTurn.Request, question: Question?, in paused: LiveRun) {
        guard saveContinuation(paused, answer: answer) else {
            paused.pendingQuestion = paused.pendingQuestion ?? question
            paused.draftAnswer = answer
            refuse(answer, reason: Self.chatFullReason)
            return
        }
        paused.pendingQuestion = nil
        paused.answeredQuestion = question
        paused.pendingAnswer = answer
        paused.draftAnswer = nil
    }

    /// An answer's check failed or was cancelled: the turn goes back to its open question, in the slot it kept, with the
    /// answer back in the question. Nothing is left running.
    private func reopenQuestion(_ live: LiveRun, id: String) {
        resumingRuns.removeValue(forKey: id)
        guard scheduler.running.contains(where: { $0.id == id }) else { return }
        scheduler.pause(id: id)
        if live.run.turn.continuation != nil || project.agentThread?.turns.first(where: { $0.id == live.run.turn.id })?.continuation != nil {
            live.run.turn.continuation = nil
            if let next = try? AgentTurns.setContinuation(project, turnId: live.run.turn.id, nil, pinned: pinnedTurnIDs), next != project {
                project = next
                projectRevision &+= 1
            }
        }
        live.pendingQuestion = live.answeredQuestion
        live.draftAnswer = live.pendingAnswer
        live.answeredQuestion = nil
        live.pendingAnswer = nil
        pausedRuns[id] = live
    }

    public static let chatFullReason = "This chat is full. Start a new chat or remove queued requests."
    public static let staleResumeReason = "This request is no longer in the chat history, so it can't resume. Send it again to start over."

    /// Rows history retention must keep whole: a resume's row from the moment Resume is accepted until its run ends,
    /// and every running turn's row. Every save of this thread passes them, the app's edits included.
    public var pinnedTurnIDs: Set<String> {
        Set(resumingRuns.values.map(\.run.turn.id)).union(activeRuns.values.map(\.run.turn.id))
    }

    /// A request refused after `send` returned, as when its preflight can't save it while it waits. The app shows the
    /// reason on that request's own composer line and restores its text; it never shares a status with other turns.
    public struct RefusedRequest: Equatable, Sendable {
        public let request: AgentTurn.Request
        public let reason: String
    }

    private var refusedRequests: [RefusedRequest] = []

    /// The requests refused since the last call, oldest first.
    public func takeRefusedRequests() -> [RefusedRequest] {
        defer { refusedRequests.removeAll() }
        return refusedRequests
    }

    private func refuse(_ request: AgentTurn.Request, reason: String) {
        refusedRequests.append(.init(request: request, reason: reason))
    }

    /// Saves a queued row for a request waiting in the queue. False means the chat can't hold it.
    private func persistQueuedRequest(_ requestID: String) -> Bool {
        guard let pending = pendingRequests[requestID] else { return false }
        if pending.turnID != nil { return true }
        let turnID = allocateTurnID()
        let queuedTurn = AgentTurn(id: turnID, createdAt: now(), request: pending.request,
                                   connector: connector.id.rawValue, model: model, state: .queued)
        guard (try? save(queuedTurn)) != nil else { return false }
        pendingRequests[requestID] = (pending.request, turnID)
        return true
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

    /// Returns the reason when the request is refused inline and nothing was queued or sent. `startsNewTurn` (an edit sent
    /// from Notes) never answers a waiting question: it is its own request, like a skill. `onAccepted` runs once the
    /// request is admitted, queued or started.
    @discardableResult
    public func send(_ request: AgentTurn.Request, startsNewTurn: Bool = false, onAccepted: () -> Void = {}) async -> String? {
        // A cancelled caller never enqueues. Cancellation can arrive from another thread at any moment, even without
        // a suspension, so this is checked again right before admitting the request and once more after launch.
        guard !Task.isCancelled else { return nil }
        let shouldWait = !isRunning
        var stamped = request
        stamped.aim = stamped.aim ?? .clip(openClipID)
        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)

        if !startsNewTurn, stamped.skill == nil, stamped.styleKit == nil, let paused = matchingPausedQuestion(for: scope) {
            await answer(turnID: paused.run.turn.id, answer: stamped)
            return nil
        }

        // Cancellation can arrive from another thread while the scope resolves: check again before admitting it.
        guard !Task.isCancelled else { return nil }
        let requestID = allocateRequestID()
        pendingRequests[requestID] = (stamped, nil)
        let entry = AgentChatScheduler.Entry(id: requestID, scope: scope)
        let started: [AgentChatScheduler.Entry]
        if approvalNeeded != nil || awaitingResume {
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

    /// Returns the reason when the request is refused inline and nothing was queued or sent.
    @discardableResult
    public func steer(_ request: AgentTurn.Request) async -> String? {
        // A cancelled caller never adds work, to a running turn or to the queue.
        guard !Task.isCancelled else { return nil }
        var stamped = request
        if stamped.aim == nil, let open = openClipID { stamped.aim = .clip(open) }
        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)
        if let target = steeringTarget(for: scope) {
            target.pendingSteering.append(request)
            return nil
        }
        return await send(request)
    }

    /// Whether a request that is running, checking or waiting on a question could still publish over this change's clips: the
    /// change card acts on any other change while other clips' turns run (#110 under #112).
    public func mayPublishOver(turnID: String, changeID: String) -> Bool {
        let scope = AgentChatScope.resolve(request: .init(text: "", aim: .change(turnID, change: changeID)), in: project)
        return (scheduler.running + scheduler.paused).contains { $0.scope.overlaps(scope) }
    }

    /// Removes a waiting request: a queued one is deleted; a turn waiting for spending approval ends, keeping its
    /// transcript, and an answer held in its turn's slot ends that turn and frees the slot (#112).
    @discardableResult
    public func removeQueued(id: String) -> Bool {
        if let paused = pausedRuns[id], paused.pendingAnswer != nil {
            stopPaused(paused)
            return true
        }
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
        if let waiting = resumingRuns.removeValue(forKey: id) { endContinuation(waiting) }
        if scheduler.queued.isEmpty { awaitingResume = false }
        clearApprovalIfIdle()
        launch(started + scheduler.schedule())
        refreshStatusAndNotify()
        return true
    }

    public func resumeQueued() {
        guard awaitingResume else { return }
        awaitingResume = false
        for item in scheduler.queued {
            if let pending = pendingRequests[item.id] {
                let scope = AgentChatScope.resolve(request: pending.request, in: project, defaultClipID: openClipID)
                scheduler.updateQueuedEntry(id: item.id, scope: scope)
            }
        }
        guard approvalNeeded == nil else {
            refreshStatusAndNotify()
            return
        }
        let started = scheduler.schedule()
        launch(started)
        refreshStatusAndNotify()
    }

    public func stop() {
        guard isRunning else { return }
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
        refreshStatusAndNotify()
    }

    public func close() {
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
        pendingRequests.removeAll()
        approvalNeeded = nil
        approvalDeferred = false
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

    /// Ends a turn paused on its question, or holding an answer for spending approval: it stops, keeps its transcript,
    /// and frees its slot for the next request.
    private func stopPaused(_ paused: LiveRun) {
        pausedRuns.removeValue(forKey: paused.run.requestID)
        paused.pendingQuestion = nil
        paused.answeredQuestion = nil
        paused.draftAnswer = nil
        if paused.pendingAnswer != nil || paused.run.turn.continuation != nil {
            endContinuation(paused)
        } else if var current = project.agentThread?.turns.first(where: { $0.id == paused.run.turn.id }), current.state == .running {
            current.state = .stopped
            _ = try? save(current)
        }
        let started = scheduler.stop(id: paused.run.requestID)
        lastTerminalStatus = .stopped
        clearApprovalIfIdle()
        launch(started + scheduler.schedule())
        refreshStatusAndNotify()
    }

    public func answer(turnID: String, answer: AgentTurn.Request) async {
        // A cancelled caller leaves the question open and sends nothing.
        guard !Task.isCancelled else { return }
        guard let paused = pausedRuns.values.first(where: { $0.run.turn.id == turnID && $0.pendingQuestion != nil }),
              let current = project.agentThread?.turns.first(where: { $0.id == turnID }) else { return }
        paused.run.turn = current
        if approvalNeeded != nil {
            // The thread needs spending approval: the answer waits in the row, holding its slot, until Allow (#112).
            holdAnswer(answer, question: paused.pendingQuestion, in: paused)
            refreshStatusAndNotify()
            return
        }
        let shouldWait = !isRunning
        pausedRuns.removeValue(forKey: paused.run.requestID)
        paused.answeredQuestion = paused.pendingQuestion
        paused.pendingQuestion = nil
        paused.draftAnswer = nil
        paused.pendingAnswer = answer
        // The paused turn kept its slot, so the answer resumes at once and never queues.
        guard let resumed = scheduler.resume(id: paused.run.requestID) else { return }
        resumingRuns[resumed.id] = paused
        launch([resumed])
        refreshStatusAndNotify()
        if shouldWait {
            await waitForEntry(requestID: resumed.id, scope: resumed.scope)
        } else if Task.isCancelled {
            // As with a parallel send: its launched task can't run before this main-actor code returns.
            stopEntry(id: resumed.id)
        }
    }

    /// Answers the thread's spending approval (#112). Allow approves the thread, and waiting work resumes in queue order:
    /// answers in the slots they kept, then Up next. Not Now closes the banner and drops nothing; each waiting row keeps its
    /// own Allow and ×.
    public func respond(to approval: AgentChatApproval, allow: Bool) async {
        // Another clip can still be checking its connector when the creator answers; the answer
        // applies to the thread, so it must not wait for that check or be dropped by it.
        guard approvalNeeded == approval, approval.threadID == threadID else { return }
        guard allow else {
            approvalDeferred = true
            refreshStatusAndNotify()
            return
        }
        lastTerminalStatus = .idle
        keyApprovedThreads.insert(approval.threadID)
        approvalNeeded = nil
        approvalDeferred = false
        var started: [AgentChatScheduler.Entry] = []
        for entry in scheduler.paused {
            guard let paused = pausedRuns[entry.id], paused.pendingAnswer != nil,
                  let resumed = scheduler.resume(id: entry.id) else { continue }
            pausedRuns.removeValue(forKey: entry.id)
            resumingRuns[resumed.id] = paused
            started.append(resumed)
        }
        started += scheduler.schedule()
        launch(started)
        refreshStatusAndNotify()
        for entry in started {
            await waitForEntry(requestID: entry.id, scope: entry.scope)
        }
    }

    public func resume(with answer: AgentTurn.Request? = nil) async {
        if let paused = openQuestions.first {
            guard let answer else { return }
            await self.answer(turnID: paused.turnID, answer: answer)
            return
        }
        guard !isRunning, let live = resumableRun else { return }
        guard let current = project.agentThread?.turns.first(where: { $0.id == live.run.turn.id }) else {
            // Its row left the history: the Resume is stale, and nothing is saved or put back.
            resumableRun = nil
            refuse(live.run.turn.request, reason: Self.staleResumeReason)
            refreshStatusAndNotify()
            return
        }
        if case .question = status, answer == nil { return }
        resumableRun = nil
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
        for entry in entries {
            preflightingIDs.insert(entry.id)
            let task: Task<Void, Never> = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runEntry(entry)
            }
            preflightTasks[entry.id] = task
            if let existing = resumingRuns[entry.id] { existing.task = task }
        }
    }

    private func runEntry(_ entry: AgentChatScheduler.Entry) async {
        var blocker = await preflight()
        if let found = blocker, isAnswered(found) { blocker = nil }
        let wasStopping = preflightStoppingIDs.remove(entry.id) != nil
        preflightingIDs.remove(entry.id)
        let runningTask = preflightTasks.removeValue(forKey: entry.id)

        if wasStopping || Task.isCancelled {
            if let answering = resumingRuns[entry.id], answering.answeredQuestion != nil {
                // A cancelled answer goes back to its open question, with the answer in it.
                reopenQuestion(answering, id: entry.id)
                setPreflightStatus(.stopped)
                finishIdleIfNeeded()
                return
            }
            let nextEntries: [AgentChatScheduler.Entry]
            if approvalNeeded == nil && !awaitingResume {
                nextEntries = scheduler.stop(id: entry.id)
            } else {
                scheduler.stopWithoutScheduling(id: entry.id)
                nextEntries = []
            }
            if let pending = pendingRequests.removeValue(forKey: entry.id), let turnID = pending.turnID {
                removePersistedQueuedTurn(turnID)
            }
            if let resuming = resumingRuns.removeValue(forKey: entry.id) { endContinuation(resuming) }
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
                // The thread needs spending approval: nothing new starts, and this request waits, saved, until Allow (#112).
                awaitApproval(approval)
                shown = nil
                if let answering = resumingRuns[entry.id], let question = answering.answeredQuestion,
                   let answer = answering.pendingAnswer {
                    // An answer waits in its turn's row, keeping the slot its question held.
                    reopenQuestion(answering, id: entry.id)
                    if let paused = pausedRuns[entry.id] { holdAnswer(answer, question: question, in: paused) }
                } else if let resuming = resumingRuns[entry.id] {
                    // A Resume or a turn that stopped at a step boundary waits in Up next as a saved continuation.
                    scheduler.requeueFront(id: entry.id)
                    if !saveContinuation(resuming, answer: resuming.pendingAnswer) {
                        _ = scheduler.removeQueuedWithoutScheduling(id: entry.id)
                        resumingRuns.removeValue(forKey: entry.id)
                        refuse(resuming.pendingAnswer ?? resuming.run.turn.request, reason: Self.chatFullReason)
                    }
                } else {
                    scheduler.requeueFront(id: entry.id)
                    if !persistQueuedRequest(entry.id) {
                        // The chat can't hold it while it waits; drop it rather than keep it only in memory, and refuse it
                        // on its own line so another turn's status can't hide the reason.
                        _ = scheduler.removeQueuedWithoutScheduling(id: entry.id)
                        if let dropped = pendingRequests.removeValue(forKey: entry.id) { refuse(dropped.request, reason: Self.chatFullReason) }
                    }
                }
                clearApprovalIfIdle()
                nextEntries = scheduler.schedule()
            } else if let answering = resumingRuns[entry.id], answering.answeredQuestion != nil {
                // The answer's check failed: the turn goes back to its open question, with the answer in it.
                reopenQuestion(answering, id: entry.id)
            } else {
                if approvalNeeded == nil && !awaitingResume {
                    nextEntries = scheduler.stop(id: entry.id)
                } else {
                    scheduler.stopWithoutScheduling(id: entry.id)
                }
                if let pending = pendingRequests.removeValue(forKey: entry.id), let turnID = pending.turnID {
                    removePersistedQueuedTurn(turnID)
                }
                if let resuming = resumingRuns.removeValue(forKey: entry.id) {
                    // A waiting turn whose check failed stops where it was; Resume tries it again, answer included.
                    let answer = resuming.pendingAnswer
                    endContinuation(resuming)
                    if let answer { resuming.pendingSteering.insert(answer, at: 0) }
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
            guard var thread = project.agentThread,
                  let index = thread.turns.firstIndex(where: { $0.id == resuming.run.turn.id }) else {
                // Its row left the history before the Resume could start (it was evicted while the Resume waited for
                // spending approval): refuse the stale Resume. Nothing is saved, so no old row or bought event comes back.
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
            resuming.stopping = false
            resuming.run.turn = thread.turns[index]
            resuming.run.turn.state = .running
            resuming.run.turn.continuation = nil
            thread.turns[index].state = .running
            thread.turns[index].continuation = nil
            project.agentThread = thread
            projectRevision &+= 1
            // A held answer goes out first, ahead of anything steered in meanwhile.
            if let answer = resuming.pendingAnswer { resuming.pendingSteering.insert(answer, at: 0) }
            resuming.pendingAnswer = nil
            resuming.answeredQuestion = nil
            resuming.draftAnswer = nil
            live = resuming
        } else if let pending = pendingRequests.removeValue(forKey: entry.id) {
            let turnID = pending.turnID ?? allocateTurnID()
            let createdAt = pending.turnID.flatMap { id in project.agentThread?.turns.first(where: { $0.id == id })?.createdAt } ?? now()
            // A queued request re-checks its mark when it goes out, not when it was queued (ADR-R48).
            let request = outgoing(pending.request)
            let turn = AgentTurn(id: turnID, createdAt: createdAt, request: request,
                                 connector: connector.id.rawValue, model: model)
            if pending.turnID != nil { _ = try? save(turn) }
            else if !fitsInThread(turn) {
                // The chat can't hold the new row: refuse the request on its own composer line before anything is sent,
                // even with a free slot, so the app restores or quotes it.
                refuse(pending.request, reason: Self.chatFullReason)
                let nextEntries = scheduler.stop(id: entry.id)
                launch(nextEntries)
                refreshStatusAndNotify()
                finishIdleIfNeeded()
                return
            }
            let run = Run(requestID: entry.id, scope: entry.scope, turn: turn,
                          range: AgentAimBounds.resolveRange(request.aim, project: project))
            live = LiveRun(run: run, startedAt: now())
            live.task = runningTask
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

        activeRuns[entry.id] = live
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

            if let question = pausedOnQuestion {
                live.pendingQuestion = question
                pausedRuns[live.run.requestID] = live
                lastTerminalStatus = .question(question)
                // It keeps its slot while the question is open, so nothing else starts here.
                scheduler.pause(id: live.run.requestID)
                refreshStatusAndNotify()
            } else {
                // A turn whose check found metered billing waits at its step boundary as a saved continuation (#112).
                let parked = waitsForApproval && parkForApproval(live)
                if waitsForApproval && !parked {
                    outcome = .failed(Self.chatFullReason)
                    if (try? finish(live, status: outcome)) == nil { saveFailed = true }
                }
                if resumable && !saveFailed && !parked { resumableRun = live }
                let undelivered = live.pendingSteering
                live.pendingSteering.removeAll()
                var droppedSteering: [AgentTurn.Request] = []
                if !undelivered.isEmpty && (parked || outcome != .stopped) {
                    for req in undelivered.reversed() {
                        var stamped = req
                        stamped.aim = stamped.aim ?? live.run.turn.request.aim ?? .clip(openClipID)
                        let scope = AgentChatScope.resolve(request: stamped, in: project, defaultClipID: openClipID)
                        let reqID = allocateRequestID()
                        pendingRequests[reqID] = (stamped, nil)
                        scheduler.enqueueFrontWithoutScheduling(.init(id: reqID, scope: scope))
                        if !persistQueuedRequest(reqID) {
                            _ = scheduler.removeQueuedWithoutScheduling(id: reqID)
                            pendingRequests.removeValue(forKey: reqID)
                            droppedSteering.insert(req, at: 0)
                        }
                    }
                }
                // Steering the chat can't hold is refused on its own line, not in this turn's status.
                for req in droppedSteering { refuse(req, reason: Self.chatFullReason) }
                if parked {
                    // Ahead of its own undelivered steering: it resumes first after Allow, in the order it started.
                    scheduler.stopWithoutScheduling(id: live.run.requestID)
                    resumingRuns[live.run.requestID] = live
                    scheduler.enqueueFrontWithoutScheduling(.init(id: live.run.requestID, scope: live.run.scope, isResume: true))
                    refreshStatusAndNotify()
                } else {
                    lastTerminalStatus = outcome
                    let nextEntries = scheduler.finish(id: live.run.requestID)
                    // Notify terminal state before starting the next turn so sequential announcements fire cleanly.
                    refreshStatusAndNotify()
                    if !nextEntries.isEmpty && approvalNeeded == nil {
                        launch(nextEntries)
                        refreshStatusAndNotify()
                    }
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
                if index > 0, let blocker = await preflight(), !isAnswered(blocker) {
                    if case .approvalRequired(let approval) = blocker {
                        // The thread needs spending approval: stop at this step boundary and wait, saved, until Allow.
                        awaitApproval(approval)
                        waitsForApproval = true
                        outcome = blocker
                        return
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
                let steers = live.pendingSteering.map(outgoing)
                live.pendingSteering.removeAll()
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
                        raw = try await complete(in: live) { await self.checkedRequest(live, pictures: &marked) }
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
            // A request saved while it queued became a running row at launch; it did nothing, so drop it.
            if let next = try? AgentTurns.removeUnstarted(project, turnId: live.run.turn.id, pinned: pinnedTurnIDs), next != project {
                project = next
                projectRevision &+= 1
                onChange?()
            }
        } catch {
            outcome = live.stopping || Task.isCancelled ? .stopped : failure(error, turn: live.run.turn)
            resumable = outcome != .stopped
            do { try finish(live, status: outcome) }
            catch {
                saveFailed = true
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
        var marked = await newMarkImages(live)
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
        // Checked right before the request is built and sent, with no suspension between: the project can change while
        // the tools host starts.
        recheckMarks(&live.run, pictures: &marked)
        let aim = aimContext(live.run)
        var request = LLMRequest(feature: .agentChat, system: prompt.harnessSystem,
            instruction: prompt.harnessInstruction(turn: live.run.turn, thread: history(excluding: live.run.turn.id), aim: aim,
                                                   steering: live.run.steering.map(AgentChatPrompt.json), reviewLevel: reviewLevel,
                                                   claude: mode == .claude, recordingNotes: notesBlock(live.run.turn.request, aim: aim),
                                                   projectKit: project.styleKit, learnings: learningsBlock(live.run.turn)),
            schemaName: "agent_turn", schema: prompt.harnessSchema, maxOutputTokens: 4096, effort: effort,
            timeout: .seconds(120), tag: "agent-chat-session-v1")
        request.agentChatKeyApproved = keyApprovedThreads.contains(threadID)
        request.harnessConnection = host.connection
        if !marked.isEmpty { request.images = marked.map(\.image) }
        let finalRequest = request
        let task = Task { try await self.sendWithThoughts(finalRequest, in: live) }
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
    private func complete(in live: LiveRun, _ build: () async -> LLMRequest) async throws -> RawCompletion {
        live.activeStep = .init(ordinal: 0, kind: nil, labelKey: "connector", targetClipID: nil, startedAt: now())
        refreshStatusAndNotify()
        defer { live.activeStep = nil; refreshStatusAndNotify() }
        let retries = [2, 8, 30]
        for seconds in retries {
            do { return try await sendWithThoughts(await build(), in: live) }
            catch let error as LLMError where error == .network || error == .timeout {
                guard !live.stopping, !Task.isCancelled else { throw CancellationError() }
                try await delay(.seconds(seconds))
                guard !live.stopping, !Task.isCancelled else { throw CancellationError() }
            }
        }
        return try await sendWithThoughts(await build(), in: live)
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
        default: .failed("The chat step failed. The project and paid output are intact.")
        }
    }

    private var threadID: String { project.agentThread?.id ?? "agent-\(project.id)" }

    public func hasKeyApproval(for id: ConnectorID) -> Bool {
        connector.id == id && keyApprovedThreads.contains(threadID)
    }

    private func preflight() async -> Status? {
        guard [.claudeCode, .codex, .anthropic, .openai, .ollama, .lmstudio].contains(connector.id) else {
            return .unavailable(.unavailable(reason: "This connector isn't available for agent chat."))
        }
        let availability = await connector.status()
        guard availability == .ready else { return .unavailable(availability) }
        let signIn: CLISignIn
        switch connector.id {
        case .ollama, .lmstudio: return nil
        case .claudeCode, .codex:
            guard let billing = CLISignIn.agentChatBilling(await connector.knownCLIAuthMethod(), connector: connector.id) else {
                return .unavailable(.unavailable(reason: "VoxClip couldn't tell how this connector is signed in."))
            }
            signIn = billing
        default: signIn = .apiKey
        }
        guard signIn == .apiKey, !keyApprovedThreads.contains(threadID) else { return nil }
        return .approvalRequired(.init(connector: connector.id, model: model, estimatedUSD: estimatedUSD, threadID: threadID))
    }

    /// Whether the thread can hold a new row for this turn. Only the chat being full refuses it.
    private func fitsInThread(_ turn: AgentTurn) -> Bool {
        do { _ = try AgentTurns.record(turn, in: project, threadId: threadID, pinned: pinnedTurnIDs) }
        catch AgentTurns.Refusal.threadFull { return false }
        catch { return true }
        return true
    }

    /// Saves a turn that stopped at a step boundary for spending approval as a continuation in its row (#112). False when
    /// the chat can't hold it.
    private func parkForApproval(_ live: LiveRun) -> Bool {
        var turn = live.run.turn
        turn.state = turn.changes.isEmpty ? .running : .pending
        turn.continuation = .init()
        guard (try? save(turn)) != nil else { return false }
        live.run.turn = turn
        return true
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
    func save(_ turn: AgentTurn, in candidate: Project? = nil, appliedProposal: Bool = false) throws -> Project? {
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
        let next = try AgentTurns.record(checkpoint, in: basis, threadId: thread.id, pinned: pinnedTurnIDs)
        project = next
        projectRevision &+= 1
        let saved: Project?
        if appliedProposal, let saveProposal { saved = saveProposal(next) } else { saved = next }
        if project == next { project = saved ?? previous }
        onChange?()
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

    public var reviewLevel: AgentReviewLevel = .balanced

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
    private func checkedRequest(_ live: LiveRun, pictures: inout [(aim: AgentAim, image: LLMImage)]) async -> LLMRequest {
        var request: LLMRequest
        var attempts = 0
        repeat {
            let revision = projectRevision
            recheckMarks(&live.run, pictures: &pictures)
            request = await makeRequest(live.run)
            if projectRevision == revision { break }
            attempts += 1
            // Still changing after several builds (other turns saving): the last build stands, without any picture
            // whose frame was cut meanwhile.
            if attempts == 4 { recheckMarks(&live.run, pictures: &pictures) }
        } while attempts < 4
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
        request.agentChatKeyApproved = keyApprovedThreads.contains(threadID)
        return request
    }
}
