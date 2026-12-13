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
    public private(set) var status: Status = .idle
    public var activity: AgentChatActivity { activity(withWorkers: agentWorkers.snapshot) }
    public func activity(withWorkers workers: [AgentChatActivity.Worker]) -> AgentChatActivity {
        var visible = workers
        if activeHarness != nil, let step = activeStep, let target = step.targetClipID,
           let index = project.edits.clips.firstIndex(where: { $0.id == target }),
           !visible.contains(where: { $0.clipNumber == index + 1 }) {
            let state: AgentChatActivity.Worker.State = step.kind == .proposeTimeline ? .applying : .checking
            visible.append(.init(id: "harness-\(step.ordinal)", clipNumber: index + 1, state: state,
                                 startedAt: step.startedAt, endedAt: nil))
        }
        return .init(state: status, turnID: activityTurnID, startedAt: activityStartedAt, endedAt: activityEndedAt,
                     activeStep: activeStep, finishedSteps: finishedSteps, workers: visible, thoughtSummary: thoughtSummary)
    }
    private let agentWorkers: AgentChatWorkers
    private var activityTurnID: String?
    private var activityStartedAt: Date?
    private var activityEndedAt: Date?
    private var activeStep: AgentChatActivity.Step?
    private var finishedSteps: [AgentChatActivity.FinishedStep] = []
    private var thoughtSummary = ""
    private var thoughtAttempt: UUID?
    private var activeHarness: HarnessHTTP?
    private var harnessTask: Task<RawCompletion, Error>?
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
    #if DEBUG
    /// Test seam: awaited with the rest of a request's preparation, before its marks are checked (#114 K2).
    var preparingRequest: (@MainActor () async -> Void)?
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
    /// A request the session accepted and never sent, with the number it was accepted under. The app quotes it under that
    /// number, never by its text, so two requests with the same words are both quoted (#114 C5).
    public struct UnsentRequest: Sendable, Equatable {
        public let order: Int
        public let request: AgentTurn.Request
    }
    /// Called with the accepted requests that never went out, in the order they were accepted: steers whose turn's preflight
    /// failed or was stopped, and whatever was still queued when the session settled. They are dropped, never sent with a
    /// later turn (#114 X1, C1).
    public var onUnsent: (@MainActor ([UnsentRequest]) -> Void)?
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
    var active = false
    var stopping = false
    /// Requests waiting for a turn. A steer that didn't go out before its run finished waits here with its aimed row. A
    /// request accepted while a question was open, with nothing else running or waiting, answers it (#114 round 9).
    private var queue: [Queued] = []
    private var steering: [Steer] = []
    /// The steers taken for the request being prepared. They count as sent only when that request goes out (#114 Y5).
    private var preparing: [Steer] = []
    /// The notices about the request being prepared: a cut mark, a picture that couldn't be taken, pictures past the limit.
    /// They are told only when that request goes out, and dropped when it doesn't (#114 I4).
    private var provisional: [@MainActor () -> Void] = []
    /// The retry snapshot of a turn that ran out of steps, was blocked or failed. A question ends its turn, so nothing is
    /// kept for one (#114 round 8). Each write is numbered, and so is each resume that takes it, so a run suspended again
    /// after a resume, or a Continue that was blocked, is a new suspension (#114 H4, I2).
    private var suspended: Run? { didSet { suspensions += 1 } }
    private var suspensions = 0
    /// A steer that waited in the queue and now opens its own turn. Like any steer, it counts as sent only when that turn's
    /// request goes out (#114 Z7).
    private var promoted: Steer?
    /// How many requests and steers this session accepted: each takes the next number, so what is quoted back keeps the
    /// order the creator gave it (#114 W2, W3).
    private var accepted = 0
    /// The questions turns ended with in this session, by turn instance. The answer options live only here; each card stays
    /// with its turn, and only the thread's latest turn can be answered (#114 round 9).
    public private(set) var questions: [TurnKey: Question] = [:]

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
    /// then and sent to the connector selected then (#114 round 8).
    public struct AskedQuestion: Sendable, Equatable {
        public let turn: TurnKey
        public let question: Question
    }

    private struct Queued {
        var request: AgentTurn.Request
        var startsNewTurn: Bool
        var steer: Steer?
        /// The question this request answers, bound when it was accepted (#114 XM4).
        var answers: AskedQuestion?
        /// When it was accepted: a steer keeps its own number (#114 W2, W3).
        var order: Int
    }

    /// An accepted steer and its aimed row as it was then. The steered revision is checked against it: a row kept, chosen
    /// or undone meanwhile makes the revision stale (#114 V3).
    struct Steer {
        var request: AgentTurn.Request
        var row: AgentChange?
        /// When it was accepted (#114 W3).
        var order: Int
    }

    /// A request or steer that never went out, with when it was accepted.
    private typealias Unsent = (order: Int, request: AgentTurn.Request)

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
        var turn: AgentTurn
        var range: AgentAimBounds.Range?
        var checkedInput: CheckInput?
        var results: [JSONValue] = []
        var images: [LLMImage] = []
        /// The steers that went out in this run, rendered into each request after their marks are checked again.
        var steering: [AgentTurn.Request] = []
        var feedback: String?
        var refusal: String?
        var refusedTool: String?
        var didMatchRetry = false
        var claims: [String] = []
        /// The marks whose pictures already went out in this run; a steer with a new mark sends its own (ADR-R48).
        var sentMarks: [AgentAim] = []
        /// The marks on the messages going out with the next request, in order: the turn's own, then each steer's.
        var outgoingMarks: [AgentAim] = []
        /// The question this turn's request answers: it goes out with the answer (#114 round 8).
        var question: String?
        /// The message's own aim when it was a mark: the mark, or its clip once its frame is cut. It goes out with the message
        /// whatever aim a steer moves the run to, so "this" still has its place (#114 J3).
        var ownAim: AgentAim?
        /// The aimed change as it was when the turn (or its latest steer) took aim. A revision of a row kept, chosen or
        /// undone since then is stale (#114 T4).
        var aimedChange: AgentChange?
    }

    nonisolated static func aimedChange(_ aim: AgentAim?, in project: Project) -> AgentChange? {
        guard let aim, aim.kind == .change, let turnID = aim.turnId, let changeID = aim.changeId else { return nil }
        return project.agentThread?.turns.first { $0.id == turnID }?.changes.first { $0.id == changeID }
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
        self.estimatedUSD = estimatedUSD
        self.effort = effort; self.stepBudget = max(1, stepBudget); self.defaultMode = defaultMode; self.context = context
        self.projectURL = projectURL; self.decodeFrames = decodeFrames
        self.music = music; self.check = check; self.delay = delay; self.now = now
        prompt = try AgentChatPrompt(shared: shared)
    }

    public func updateProject(_ live: Project) {
        guard live.id == project.id else { return }
        project = live
    }

    /// The question the thread's latest turn ended with, derived from the project: none once any later turn exists, the
    /// turn is gone or the project holds a version of it that didn't end with the question (#114 round 9, W5).
    public var openQuestion: AskedQuestion? {
        guard let last = project.agentThread?.turns.last, let question = questions[TurnKey(last)],
              Self.ended(last, with: question) else { return nil }
        return .init(turn: TurnKey(last), question: question)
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

    /// Whether a request waits to go out. An idle session holds a queue only behind a key approval: every drain and resume
    /// ends in `settle()` (#114 round 9, A3, A6).
    public var hasWaitingRequests: Bool { !queue.isEmpty }

    /// A session built for another connector or model takes over the question cards, so an answer still carries its
    /// question (#114 round 8).
    public func adopt(_ cards: [TurnKey: Question]) { questions.merge(cards) { own, _ in own } }

    /// The turn this session still runs: a restored snapshot keeps only it running (#114 round 7).
    public var liveTurnID: String? { active ? activityTurnID : nil }

    /// The aim of the request being checked or worked on: the queued request a preflight checks or the running turn as its
    /// steers retarget it. Nil when nothing is in flight (#114 R8).
    public private(set) var workingAim: AgentAim?

    /// Sends `request`, or refuses it and hands it back unaccepted: a local server with no model selected can't chat.
    /// That refusal is about this one request, so it leaves the session's status alone; the composer never offers Send in
    /// that state, and this is only its backstop.
    @discardableResult
    public func send(_ request: AgentTurn.Request, startsNewTurn: Bool = false, onAccepted: () -> Void = {}) async -> AgentTurn.Request? {
        guard !Task.isCancelled else { return nil }
        if Self.needsModel(connector.id, model: model) { return request }
        // Accepted after the question with nothing else running or waiting, an ordinary request answers it. A skill, a style
        // kit or a new turn starts something else (#114 XM4).
        let answering = !active && queue.isEmpty && !startsNewTurn && request.skill == nil && request.styleKit == nil
        accepted += 1
        queue.append(.init(request: request, startsNewTurn: startsNewTurn, answers: answering ? openQuestion : nil, order: accepted))
        onAccepted()
        await drain()
        return nil
    }

    /// Ollama and LM Studio have no default model: chat with one needs a selected model, whatever the server reports.
    public static func needsModel(_ id: ConnectorID, model: String) -> Bool {
        id.isLocalServer && model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The steers waiting in the queue to open their own turns, taken out of it in order; requests the creator queued stay
    /// (#114 Z3, V5).
    private func takeWaitingSteers() -> [Unsent] {
        let waiting: [Unsent] = queue.filter { $0.steer != nil }.map { ($0.order, $0.request) }
        queue.removeAll { $0.steer != nil }
        return waiting
    }

    /// Everything still queued, steers and the creator's requests, taken out of it (#114 W2).
    private func takeQueue() -> [Unsent] {
        let waiting: [Unsent] = queue.map { ($0.order, $0.request) }
        queue.removeAll()
        return waiting
    }

    public func steer(_ request: AgentTurn.Request) async {
        if active && !stopping { accept(steer: request) }
        else { await send(request) }
    }

    /// Records the steer's aimed row now, while the creator can still act on it, not when the steer goes out (#114 V3).
    private func accept(steer request: AgentTurn.Request) {
        accepted += 1
        steering.append(.init(request: request, row: Self.aimedChange(request.aim, in: project), order: accepted))
    }

    /// Drops the accepted steers that never went out, because their turn's preflight failed or the turn was stopped, with
    /// whatever else `waiting` returns, and quotes them once in the order they were accepted. They never go out with a later
    /// turn (#114 X1, W2, W3).
    private func dropUnsent(_ waiting: [Unsent] = []) {
        quote(waiting + takeSteering())
    }

    /// The steers being prepared or steering, taken out in the order they were accepted.
    private func takeSteering() -> [Unsent] {
        let taken: [Unsent] = (preparing + steering).map { ($0.order, $0.request) }
        preparing.removeAll()
        steering.removeAll()
        return taken
    }

    /// Hands back one batch of unsent requests, sorted by when they were accepted; nothing when it is empty.
    private func quote(_ batch: [Unsent]) {
        let sorted = batch.sorted { $0.order < $1.order }.map { UnsentRequest(order: $0.order, request: $0.request) }
        guard !sorted.isEmpty else { return }
        onUnsent?(sorted)
    }

    /// The notice for dropped steers: “Not sent: “…””, quoting each in order (#114 X1).
    public nonisolated static func notSentNotice(_ texts: [String]) -> String {
        "Not sent: " + texts.map { "“\($0)”" }.joined(separator: ", ")
    }

    /// The answer as it goes out: it carries the question it answers (#114 round 8).
    nonisolated static func answerMessage(question: String, answer: String) -> String {
        "You asked: “\(question)” My answer: \(answer)"
    }

    public func stop() {
        guard active else { return }
        stopping = true
        activeHarness?.stop()
        harnessTask?.cancel()
    }

    public func respond(to approval: AgentChatApproval, allow: Bool) async {
        guard !active, status == .approvalRequired(approval), approval.threadID == threadID else { return }
        guard allow else {
            // The declined batch is taken and everything it held cleared before anything hears of the decline, and only that
            // batch is quoted after: a notification that starts or steers a new request can't have that work taken by this
            // decline (#114 D2, F2, H3).
            let declined = takeWaitingSteers() + takeSteering()
            queue.removeAll()
            suspended = nil
            setStatus(.idle)
            quote(declined)
            return
        }
        keyApprovedThreads.insert(approval.threadID)
        // Allow goes on only with what it allowed: the queue as it was and the suspension it was asked about. A notification
        // that sends, steers or continues owns them after it, and a newer suspension, or one a resume took, is left alone
        // (#114 F2, H4, I2).
        let owned = (accepted: accepted, suspension: suspensions)
        setStatus(.idle)
        guard !active, accepted == owned.accepted, suspensions == owned.suspension else { return }
        if suspended != nil { await resume() } else { await drain() }
    }

    /// Continues a turn that ran out of steps or was blocked mid-run, found by its ID wherever it is in the thread (#114 Z13).
    /// Unless it goes on into the queue, it ends in `settle()`: nothing is sent, and the steers accepted meanwhile and
    /// everything still queued are quoted back once (#114 X1, V5, W2, A3).
    public func resume() async {
        guard !active else { return }
        guard let paused = suspended, project.agentThread?.turns.contains(where: { $0.id == paused.turn.id }) == true else {
            // The turn is gone, for example after Allow on a turn Undo removed: there is nothing to continue.
            suspended = nil
            settle()
            return
        }
        active = true; stopping = false
        // Taking the pause counts as a new one, even when the check then blocks and leaves it in place (#114 I2).
        suspensions += 1
        workingAim = paused.turn.request.aim
        onChange?()
        let blocker = await preflight()
        if stopping || Task.isCancelled {
            suspended = nil
            end(.stopped)
            return
        }
        if let blocker {
            end(blocker)
            return
        }
        // The live thread after the preflight: nothing read before it is written back (#114 X2).
        guard var thread = project.agentThread, let index = thread.turns.firstIndex(where: { $0.id == paused.turn.id }) else {
            suspended = nil
            end(.idle)
            return
        }
        var run = paused
        suspended = nil
        run.turn = thread.turns[index]
        run.turn.state = .running
        thread.turns[index].state = .running
        project.agentThread = thread
        await execute(run)
        active = false; workingAim = nil
        await drain()
    }

    /// A new turn for a request. A steer that waited keeps the row it took when it was accepted (#114 V3).
    private func newRun(_ next: AgentTurn.Request, steer: Steer?) -> Run {
        let checked = outgoing(next)
        var request = checked.request
        if request.aim == nil { request.aim = .clip(openClipID) }
        let turns = project.agentThread?.turns ?? []
        let ordinal = (turns.compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1
        let turn = AgentTurn(id: "t\(ordinal)", createdAt: now(), request: request, connector: connector.id.rawValue, model: model)
        var run = Run(turn: turn, range: AgentAimBounds.resolveRange(request.aim, project: project))
        run.aimedChange = steer.map(\.row) ?? Self.aimedChange(request.aim, in: project)
        run.ownAim = next.aim?.kind == .mark ? request.aim : nil
        // Said when the run's first request goes out, and not at all if it never does (#114 H4, I4).
        if let cut = checked.cut { provisional.append { [weak self] in self?.onMarkCut?(cut) } }
        return run
    }

    private func drain() async {
        guard !active else { return }
        active = true
        // Every way out, a Stop, a blocker, cancellation (also before the first check) or the end of the queue, ends here
        // (#114 A3, A6).
        var outcome: Status?
        defer { end(outcome, preflight: true) }
        while !queue.isEmpty, !Task.isCancelled {
            if case .approvalRequired = status { break }
            suspended = nil; stopping = false
            workingAim = queue.first?.request.aim
            onChange?()
            let blocker = await preflight()
            if stopping || Task.isCancelled {
                dropCheckedRequest()
                outcome = .stopped
                break
            }
            if let blocker {
                // A turn that can't start sends none of the steers accepted for it (#114 X1); an approval keeps the queue.
                if case .approvalRequired = blocker {} else { dropCheckedRequest() }
                outcome = blocker
                break
            }
            // Nothing else takes from the queue while this drain holds the session; an empty one has nothing to send.
            guard !queue.isEmpty else { break }
            let next = queue.removeFirst()
            // A steer that waited here opens its own turn; it counts as sent only when that turn's request goes out (#114 Z7).
            promoted = next.steer
            var run = newRun(next.request, steer: next.steer)
            // An answer carries its question, built from the project as it is now, while the question's turn is still the
            // latest (#114 round 8, XM4).
            if let answers = next.answers, openQuestion == answers { run.question = answers.question.text }
            await execute(run)
        }
    }

    /// The creator's request whose check was stopped, or failed, isn't sent and leaves the queue unquoted; a steer stays to
    /// be quoted with the rest when the drain settles (#114 Y4, W2).
    private func dropCheckedRequest() {
        if queue.first?.steer == nil, !queue.isEmpty { queue.removeFirst() }
    }

    /// The only way out of a drain or a resume, so an idle session never holds a queue. Everything still queued, steers and
    /// the creator's requests, is quoted back once in the order it was accepted, with the steers being prepared or steering.
    /// A key approval keeps its queue for after Allow (#114 X1, W2, A3, A6).
    private func settle() {
        quote(settlement(keepsQueue: isAwaitingApproval(status)))
    }

    /// Ends a drain or a resume with `outcome`, or with the status it has. The session is freed and everything that won't
    /// go out is taken before anything hears of the ending, and only that batch is quoted after: a notification that sends,
    /// steers or continues starts work this ending can't take (#114 H3, H4).
    private func end(_ outcome: Status? = nil, preflight: Bool = false) {
        active = false; workingAim = nil
        provisional.removeAll()
        // A promoted steer no run claimed is quoted with the rest, never lost (#114 I3).
        let unclaimed: [Unsent] = [promoted].compactMap { $0 }.map { ($0.order, $0.request) }
        promoted = nil
        let batch = unclaimed + settlement(keepsQueue: isAwaitingApproval(outcome ?? status))
        if let outcome {
            if preflight { setPreflightStatus(outcome) } else { setStatus(outcome) }
        }
        quote(batch)
    }

    /// What a settling session takes back: the steers, and everything still queued unless a key approval keeps it for Allow.
    private func settlement(keepsQueue: Bool) -> [Unsent] {
        (keepsQueue ? [] : takeQueue()) + takeSteering()
    }

    private func isAwaitingApproval(_ status: Status) -> Bool {
        if case .approvalRequired = status { true } else { false }
    }

    private func execute(_ initial: Run) async {
        let harness = (connector.id == .claudeCode || connector.id == .codex) && connector is CLIConnector
        let harnessName = connector.id == .codex ? "Codex" : "Claude Code"
        let started = ContinuousClock.now
        var usage: [LLMUsage?] = []
        lastRequestMetrics = nil
        var dropsUnsent = false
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
            // A stopped turn, one whose check between steps failed, or one that ends with a question sends none of its steers
            // on: the promoted steer that never went out, the steers accepted while it ran and those still waiting in the
            // queue are quoted once, in the order they were accepted (#114 X1, Z3, Z7, V5, V9). Stopped is read from the
            // outcome too: a connector can report its own cancellation without Stop or a cancelled task (#114 Y4). Requests
            // the creator queued stay and go out in order; one queued before a question doesn't answer it (#114 XM2).
            let stopped = stopping || Task.isCancelled || status == .stopped
            // Notices about a request that never went out are dropped with it (#114 I4).
            provisional.removeAll()
            let unsentPromoted = promoted
            promoted = nil
            let promotedUnsent: [Unsent] = [unsentPromoted].compactMap { $0 }.map { ($0.order, $0.request) }
            if Task.isCancelled {
                // The caller's cancellation ends the drain too: nothing queued goes out, so the steers and the creator's
                // queued requests are quoted together, in the order they were accepted (#114 C1).
                dropUnsent(promotedUnsent + takeQueue())
            } else if dropsUnsent || stopped {
                dropUnsent(promotedUnsent + takeWaitingSteers())
            } else {
                // Steers left over wait behind the steers already waiting, which were accepted before them, and ahead of the
                // creator's queued requests (#114 Z7, W3). The queue is set before the promoted steer is quoted (#114 H4).
                if !(preparing + steering).isEmpty {
                    let front = queue.prefix { $0.steer != nil }.count
                    queue.insert(contentsOf: (preparing + steering).map { Queued(request: $0.request, startsNewTurn: false, steer: $0, order: $0.order) },
                                 at: front)
                }
                preparing.removeAll()
                steering.removeAll()
                quote(promotedUnsent)
            }
        }
        var run = initial
        if run.sentMarks.isEmpty, run.outgoingMarks.isEmpty, let aim = run.turn.request.aim, aim.kind == .mark { run.outgoingMarks = [aim] }
        next = []
        if activityTurnID != run.turn.id {
            activityTurnID = run.turn.id
            activityStartedAt = now()
            activityEndedAt = nil
            finishedSteps.removeAll()
        }
        workingAim = run.turn.request.aim
        do {
            // A promoted steer's turn is published only when its request goes out, so no snapshot or save holds an unsent
            // steer (#114 R11).
            if !harness, promoted == nil { try save(run.turn) }
            var index = 0
            var badReply = false
            while index < stepBudget || run.feedback != nil && run.didMatchRetry {
                if stopping || Task.isCancelled { break }
                let blocker = index > 0 ? await preflight() : nil
                // Stopped while that check waited: nothing more goes out, even when it said ready or asked for a key, and the
                // stopped turn can't be continued (#114 Y5, I8).
                if stopping || Task.isCancelled { break }
                if let blocker {
                    dropsUnsent = true
                    try finish(&run, status: blocker, resumable: true)
                    return
                }
                try retarget(&run, from: steering, publish: promoted == nil)
                // The steers are taken before any of them is said to have lost its mark, so one accepted meanwhile waits for the
                // next request (#114 H4). One accepted while the retarget was saved is in this batch, so the run takes its aim
                // too, without saving again (#114 I7).
                let taken = steering
                steering.removeAll()
                preparing += taken
                try retarget(&run, from: taken, publish: false)
                workingAim = run.turn.request.aim
                let steers = taken.map { outgoing($0.request) }
                run.steering += steers.map(\.request)
                run.outgoingMarks += steers.compactMap(\.request.aim).filter { $0.kind == .mark }
                if let cut = steers.lazy.compactMap(\.cut).first { provisional.append { [weak self] in self?.onMarkCut?(cut) } }
                let activeStep = index + 1
                setStatus(.running(run.turn.summary, step: activeStep))
                var expectedProposalInputs = project
                guard !stopping, !Task.isCancelled else { break }
                let reply: AgentChatReply
                do {
                    let raw: RawCompletion
                    if harness { raw = try await completeHarness(&run) }
                    else {
                        var pictures = await newMarkPictures(&run)
                        guard !stopping, !Task.isCancelled else { break }
                        // The picture notices are told with the step's first request, and by a retry only when what it
                        // carries changed (#114 PM1, PW2).
                        var told: PictureCounts?
                        raw = try await complete {
                            // Everything awaited comes first: the project digest, then the pictures. The marks are checked
                            // against the live project after that, and the request is built from that check with nothing
                            // awaited in between; a picture whose mark was cut leaves its slot to the next mark (#114 K2, K3).
                            let projectDigest = await self.digest()
                            #if DEBUG
                            await self.preparingRequest?()
                            #endif
                            repeat { await self.fillPictures(&pictures) }
                            while self.recheckMarks(&run, pictures: &pictures) && pictures.hasMore && !self.stopping && !Task.isCancelled
                            let counts = self.notePictures(run, pictures, told: told)
                            var request = self.makeRequest(run, digest: projectDigest)
                            if !pictures.images.isEmpty { request.images = pictures.images.map(\.image) }
                            // The request is ready: its steers go out with it now, unless the turn was stopped first (#114 Y5).
                            guard !self.stopping, !Task.isCancelled else { throw CancellationError() }
                            // A promoted steer's turn is saved first: until that save passes, the steer, those taken with it
                            // and their notices stay unsent, so a refused save quotes the steer and says nothing went (#114 J1).
                            if self.promoted != nil {
                                // A refused save sends nothing: the steers taken with the promoted steer are quoted with it,
                                // once, and none is queued again (#114 OM2, OW3).
                                do { try self.save(run.turn) } catch {
                                    dropsUnsent = true
                                    throw error
                                }
                                self.promoted = nil
                            }
                            self.markSent(&run, pictures)
                            self.preparing.removeAll()
                            self.tellProvisional()
                            told = counts
                            return request
                        }
                    }
                    usage.append(raw.usage)
                    guard !stopping, !Task.isCancelled else { break }
                    reply = try AgentChatReply(raw, harness: harness)
                    badReply = false
                } catch LLMError.invalidOutput(let reason) {
                    guard !stopping, !Task.isCancelled else { break }
                    if harness || badReply { throw LLMError.invalidOutput(reason: reason) }
                    badReply = true
                    run.feedback = "Your reply did not match agent_step: \(reason) Reply again using the required schema."
                    continue
                }
                index += 1
                run.feedback = nil
                run.turn.summary = reply.say
                if !reply.done { setStatus(.running(reply.say, step: activeStep)) }
                for call in reply.calls {
                    if stopping || Task.isCancelled { break }
                    beginActivityStep(call)
                    defer { finishActivityStep() }
                    if let applied = try await perform(call, run: &run, expectedProposalInputs: expectedProposalInputs) {
                        expectedProposalInputs = applied
                    }
                }
                if stopping || Task.isCancelled { break }
                try retarget(&run)
                // A question ends its turn, finalized like a finished one: its check refreshed if stale and its refusal said.
                // The saved summary holds the question, so the transcript and the next request's history have it (#114 V1,
                // V10).
                if let question = reply.question, mode != .claude {
                    guard await finalizeChecks(&run, refreshOnly: true) else { break }
                    run.turn.summary = AgentChatPrompt.questionSummary(say: reply.say, question: question.text)
                    // The steers it leaves are dropped, decided before anything hears of the question (#114 I6).
                    dropsUnsent = true
                    try finish(&run, status: .question(question))
                    return
                }
                guard reply.done else {
                    if harness { throw LLMError.invalidOutput(reason: "The \(harnessName) session did not finish its turn.") }
                    continue
                }
                if !harness, !steering.isEmpty, index < stepBudget { continue }
                let mismatch = AgentChatMatch.missing(in: reply.say, changes: run.turn.changes, revised: run.claims)
                if let mismatch, !harness, !run.didMatchRetry {
                    run.didMatchRetry = true
                    run.feedback = "Your summary mentions \(mismatch), but no \(mismatch) change was made. Fix it or correct the summary."
                    continue
                }
                next = reply.next
                guard await finalizeChecks(&run, mismatch: mismatch) else { break }
                if let learn = reply.learn { recordLearning(learn, turn: run.turn) }
                try finish(&run, status: .finished)
                return
            }
            if stopping || Task.isCancelled {
                try finish(&run, status: .stopped, resumable: false)
            } else {
                try finish(&run, status: .budget(stepBudget), resumable: true)
            }
        } catch HarnessFailure.toolDiscovery where !stopping && !Task.isCancelled {
            setStatus(.failed("\(harnessName) couldn't connect to VoxClip's tools. Try again."))
        } catch {
            let outcome: Status = stopping || Task.isCancelled ? .stopped : failure(error, turn: run.turn)
            do { try finish(&run, status: outcome, resumable: outcome != .stopped) }
            catch { setStatus(.failed("Couldn't save the chat turn. The project and paid output are intact.")) }
        }
    }

    /// The end of a turn that finishes or asks a question (#114 V10): the check card is run again when the checked input
    /// changed (or, for a finished turn, when there is none yet), then a claimed change that didn't happen and a refused
    /// change are said on the turn. False when the turn was stopped meanwhile.
    private func finalizeChecks(_ run: inout Run, mismatch: String? = nil, refreshOnly: Bool = false) async -> Bool {
        // The explicitly checked clip, unless a later step removed it: then check a clip that still exists.
        let liveIDs = Set(project.edits.clips.map(\.id))
        let checkedClip = (run.checkedInput?.clipID).flatMap { liveIDs.contains($0) ? $0 : nil }
        let openClip = [openClipID, project.edits.activeClipId].compactMap { $0 }.first { liveIDs.contains($0) }
        if let clip = checkedClip ?? openClip ?? project.edits.clips.first?.id {
            let explicitTargets = run.checkedInput?.targets ?? []
            let names = explicitTargets + TimelineCheck.namedPlatforms(in: run.turn.request.text)
                .filter { !explicitTargets.contains($0) }
            let input = CheckInput(project: project, clipID: clip, targets: names, turnID: run.turn.id)
            let stale = run.turn.check != nil && run.checkedInput != input
            if stale || !refreshOnly && run.turn.check == nil {
                let result = try? await check?(project, clip, names)
                if stopping || Task.isCancelled { return false }
                run.turn.check = Self.readCheck(result
                    ?? HarnessTools.timelineCheck(project: project, clipID: clip, names: names, shared: shared, projectURL: projectURL))
            }
        } else if !refreshOnly {
            run.turn.check = nil
        }
        if let mismatch { appendCheck("Claude said it added \(mismatch), but nothing changed there.", to: &run.turn) }
        if let refusal = run.refusal { appendCheck("Couldn't make this change: \(refusal)", to: &run.turn) }
        return true
    }

    private enum HarnessFailure: Error { case toolDiscovery }

    private final class HarnessRun {
        var run: Run
        var snapshot: Project
        var closed = false

        init(_ run: Run, project: Project) { self.run = run; snapshot = project }
    }

    private func completeHarness(_ run: inout Run) async throws -> RawCompletion {
        var pictures = await newMarkPictures(&run)
        let state = HarnessRun(run, project: project)
        let projectID = project.id
        let tools = try HarnessTool.mcpDefinitions(shared: shared)
        let rpc = HarnessRPC(tools: tools, allowed: HarnessTool.allCases,
                             instructions: "Read the open VoxClip project. Only the creator can spend, export, or post.",
                             requireToolDiscovery: true) {
            @MainActor [weak self] tool, args in
            guard let self, !state.closed, !self.stopping, self.project.id == projectID else {
                throw HarnessError.invalid("This chat request is no longer open.")
            }
            let call = AgentChatReply.Call(tool: tool.rawValue, args: args)
            self.beginActivityStep(call)
            self.setStatus(.running(state.run.turn.summary, step: self.finishedSteps.count + 1))
            defer { self.finishActivityStep() }
            var current = state.run
            let resultCount = current.results.count
            if let baseline = try await self.perform(call, run: &current, expectedProposalInputs: state.snapshot,
                                                     advanceOnRead: true) { state.snapshot = baseline }
            guard !state.closed, current.results.count > resultCount, let result = current.results.last else { throw LLMError.cancelled }
            state.run = current
            let output = result[ai: "result"]
            guard result[ai: "ok"].aiBool == true else {
                throw HarnessError.invalid(output[ai: "refusal"].aiString ?? AgentChatPrompt.text(output))
            }
            let images = tool == .readFrames ? current.images.map { HarnessResult.Frame(requested: 0, actual: 0, jpeg: $0.data.base64EncodedString()) } : []
            return HarnessResult(output.aiObject ?? [:], images: images)
        }
        let host = try await HarnessHTTP.start(rpc: rpc)
        activeHarness = host
        defer {
            state.closed = true
            host.stop()
            activeHarness = nil
            harnessTask = nil
            run = state.run
        }
        // Everything awaited comes first: the tool host, then the pictures. The marks are checked against the live project
        // after that, and the request and the tools' view of the run come from that check with nothing awaited in between
        // (#114 K2, K3).
        #if DEBUG
        await preparingRequest?()
        #endif
        repeat { await fillPictures(&pictures) }
        while recheckMarks(&run, pictures: &pictures) && pictures.hasMore && !stopping && !Task.isCancelled
        // A Stop from here saves the checked run, not the one from before the check (#114 NM4).
        state.run = run
        notePictures(run, pictures, told: nil)
        guard !stopping else { throw LLMError.cancelled }
        let aim = aimContext(run)
        var request = LLMRequest(feature: .agentChat, system: prompt.harnessSystem,
            instruction: prompt.harnessInstruction(turn: outgoingTurn(run), thread: history(excluding: run.turn.id), aim: aim, steering: run.steering.map(AgentChatPrompt.json),
                                                   reviewLevel: reviewLevel, claude: mode == .claude, recordingNotes: notesBlock(run.turn.request, aim: aim),
                                                   projectKit: project.styleKit, learnings: learningsBlock(run.turn)),
            schemaName: "agent_turn", schema: prompt.harnessSchema, maxOutputTokens: 4096, effort: effort,
            timeout: .seconds(120), tag: "agent-chat-session-v1")
        request.agentChatKeyApproved = keyApprovedThreads.contains(threadID)
        request.harnessConnection = host.connection
        if !pictures.images.isEmpty { request.images = pictures.images.map(\.image) }
        // The request is ready: its steers go out with it now, unless the turn was stopped first (#114 Y5).
        guard !stopping, !Task.isCancelled else { throw LLMError.cancelled }
        markSent(&run, pictures)
        state.run = run
        state.snapshot = project
        preparing.removeAll()
        promoted = nil
        tellProvisional()
        let finalRequest = request
        let task = Task { try await self.sendWithThoughts(finalRequest) }
        harnessTask = task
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
    private func complete(_ build: () async throws -> LLMRequest) async throws -> RawCompletion {
        activeStep = .init(ordinal: 0, kind: nil, labelKey: "connector", targetClipID: nil, startedAt: now())
        onChange?()
        defer { activeStep = nil; onChange?() }
        let retries = [2, 8, 30]
        for seconds in retries {
            do { return try await sendWithThoughts(try await build()) }
            catch let error as LLMError where error == .network || error == .timeout {
                guard !stopping, !Task.isCancelled else { throw CancellationError() }
                try await delay(.seconds(seconds))
                guard !stopping, !Task.isCancelled else { throw CancellationError() }
            }
        }
        return try await sendWithThoughts(try await build())
    }

    private func sendWithThoughts(_ original: LLMRequest) async throws -> RawCompletion {
        let attempt = UUID()
        thoughtAttempt = attempt
        defer {
            thoughtAttempt = nil
            if !thoughtSummary.isEmpty { thoughtSummary = ""; onChange?() }
        }
        var request = original
        request.thoughtObserver = LLMThoughtObserver { [weak self] text in
            guard let self, self.thoughtAttempt == attempt, !self.stopping else { return }
            let summary = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
            guard !summary.isEmpty, summary != self.thoughtSummary else { return }
            self.thoughtSummary = summary
            self.onChange?()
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
        if connector.id.isLocalServer { return nil }
        let signIn: CLISignIn
        switch connector.id {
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

    private func finish(_ run: inout Run, status outcome: Status, resumable: Bool = false) throws {
        // A promoted steer whose request never went out leaves no turn behind: it is quoted instead, and no later
        // request carries it as the creator's message (#114 Z7).
        if promoted != nil, run.turn.changes.isEmpty, var thread = project.agentThread {
            thread.turns.removeAll { $0.id == run.turn.id }
            project.agentThread = thread
            setStatus(outcome)
            return
        }
        switch outcome {
        case .finished:
            run.turn.completedAt = now()
            run.turn.state = mode == .claude || run.turn.changes.isEmpty && run.turn.offers.isEmpty ? .kept : .pending
        case .question:
            // A question ends its turn: it is finished, and its rows wait for review as usual (#114 round 8).
            run.turn.completedAt = now()
            run.turn.state = run.turn.changes.isEmpty && run.turn.offers.isEmpty ? .kept : .pending
        case .failed, .modelUnavailable:
            run.turn.state = run.turn.changes.isEmpty ? .failed : .partial
        default:
            run.turn.state = .stopped
        }
        try save(run.turn)
        if resumable { suspended = run }
        // Recorded with the status, so whoever it tells sees the open question (#114 round 8).
        if case .question(let question) = outcome { questions[TurnKey(run.turn)] = question }
        setStatus(outcome)
    }

    @discardableResult
    func save(_ turn: AgentTurn, in candidate: Project? = nil, appliedProposal: Bool = false) throws -> Project? {
        var basis = candidate ?? project
        let thread = basis.agentThread ?? AgentThread(id: "agent-\(project.id)", mode: mode)
        var checkpoint = turn
        if let current = thread.turns.last, current.id == turn.id {
            checkpoint.events = current.events
            let currentOffers = Dictionary(uniqueKeysWithValues: current.offers.map { ($0.id, $0) })
            checkpoint.offers = turn.offers.map { currentOffers[$0.id] ?? $0 }
        }
        basis.agentThread = thread
        let previous = project
        let next = try AgentTurns.record(checkpoint, in: basis, threadId: thread.id)
        project = next
        let saved: Project?
        if appliedProposal, let saveProposal { saved = saveProposal(next) } else { saved = next }
        if project == next { project = saved ?? previous }
        onChange?()
        return saved
    }

    var mode: AgentThread.Mode { project.agentThread?.mode ?? defaultMode }

    var openClipID: String? { context.clipID ?? project.edits.clips.first(where: \.selected)?.id }

    private func setPreflightStatus(_ value: Status) {
        activityTurnID = nil
        activityStartedAt = nil
        activityEndedAt = nil
        activeStep = nil
        finishedSteps = []
        setStatus(value)
    }

    private func setStatus(_ value: Status) {
        if case .running = value { activityEndedAt = nil }
        else if activityStartedAt != nil, activityEndedAt == nil { activityEndedAt = now() }
        status = value
        onChange?()
    }

    private func beginActivityStep(_ call: AgentChatReply.Call) {
        let kind = HarnessTool(rawValue: call.tool)
        var target = call.args[ai: "clipId"].aiString
        if kind == .proposeTimeline, case .array(let timelines) = call.args[ai: "timelines"] {
            let targets = Set(timelines.compactMap { $0[ai: "clipId"].aiString })
            target = targets.count == 1 ? targets.first : nil
        }
        activeStep = .init(ordinal: finishedSteps.count + 1, kind: kind,
                           labelKey: call.tool, targetClipID: target, startedAt: now())
        onChange?()
    }

    private func finishActivityStep() {
        guard let activeStep else { return }
        finishedSteps.append(.init(step: activeStep, endedAt: now()))
        self.activeStep = nil
        onChange?()
    }

    func appendCheck(_ line: String, to turn: inout AgentTurn) {
        turn.check = .init(ok: false, lines: (turn.check?.lines ?? []) + [line])
    }

    static func readCheck(_ value: JSONValue) -> AgentTurn.Check? {
        guard let ok = value[ai: "ok"].aiBool else { return nil }
        return .init(ok: ok, lines: value[ai: "lines"].aiArray.compactMap { $0.aiString ?? $0[ai: "text"].aiString })
    }

    func retarget(_ run: inout Run, publish: Bool = true) throws { try retarget(&run, from: steering, publish: publish) }

    /// Points the run at the newest aim among `steers`, and saves it when `publish` is set.
    private func retarget(_ run: inout Run, from steers: [Steer], publish: Bool) throws {
        guard let steered = steers.last(where: { $0.request.aim != nil }), let requested = steered.request.aim else { return }
        let aim = sendable(requested)
        guard aim != run.turn.request.aim else { return }
        run.turn.request.aim = aim
        run.range = AgentAimBounds.resolveRange(aim, project: project)
        // The row as it was when the steer was accepted: one kept, chosen or undone since makes the revision stale (#114 V3).
        run.aimedChange = steered.row
        if publish { try save(run.turn) }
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
        run.range?.context ?? AgentAimContext.build(run.turn.request.aim ?? .clip(openClipID), project: project)
    }

    /// Every request checks the run's marks again as it goes out, retries included: the turn's own, each steer's and each
    /// picture's. A mark whose frame was cut since goes as its clip aim, with no picture or coordinates, and the composer
    /// says so (ADR-R48).
    /// True when a picture was dropped because its mark was cut.
    @discardableResult
    private func recheckMarks(_ run: inout Run, pictures: inout MarkPictures) -> Bool {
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
        let dropped = pictures.images.map { sendable($0.aim) }.filter { $0.kind != .mark }
        if !dropped.isEmpty { pictures.images.removeAll { sendable($0.aim).kind != .mark } }
        // A mark cut at this check is retired for the step: its message now carries only the clip, so restoring the frame
        // doesn't bring its picture back (#114 L3).
        for aim in pictures.marks where sendable(aim).kind != .mark && !pictures.isRetired(aim) { pictures.retired.append(aim) }
        if let cut = cut ?? dropped.first { provisional.append { [weak self] in self?.onMarkCut?(cut) } }
        return !dropped.isEmpty
    }

    public var reviewLevel: AgentReviewLevel = .balanced

    /// Each marked picture travels with the message that carried the mark: the first message or a steer, at any step, in
    /// order, at most `maxMarkPictures` per request. Each picture goes once per run. Without an image, the step's prompt still
    /// carries the mark's time and coordinates; marks past the cap go that way and the composer says so. These are the
    /// step's new marks; `fillPictures` takes their pictures.
    private func newMarkPictures(_ run: inout Run) async -> MarkPictures {
        var marks: [AgentAim] = []
        for aim in run.outgoingMarks where !run.sentMarks.contains(where: { aim.isSameMark($0) }) && !marks.contains(where: { aim.isSameMark($0) }) {
            marks.append(aim)
        }
        run.outgoingMarks = []
        guard !marks.isEmpty else { return .init(marks: [], capturing: false) }
        let supportsImages = await connector.supportsImages()
        return .init(marks: marks, capturing: markedFrame != nil && supportsImages)
    }

    /// Takes pictures down the step's marks until `maxMarkPictures` are held. A picture whose mark was cut since is dropped
    /// first, and a cut mark or a picture that can't be taken leaves its place to the next mark (#114 PW5, K3).
    private func fillPictures(_ pictures: inout MarkPictures) async {
        while true {
            pictures.images.removeAll { sendable($0.aim).kind != .mark }
            guard pictures.images.count < Self.maxMarkPictures, pictures.hasMore, !stopping, !Task.isCancelled else { return }
            let aim = pictures.marks[pictures.next]
            pictures.next += 1
            guard sendable(aim).kind == .mark, !pictures.isRetired(aim) else { continue }
            if let image = await markImage(aim) { pictures.images.append((aim, image)) }
            else if pictures.capturing, !stopping, !Task.isCancelled { pictures.unavailable.append(aim) }
        }
    }

    /// Only a picture that goes out counts as sent: one past the cap, or one whose mark was cut before the request was
    /// ready, sends its picture when it is steered again (#114 K3).
    private func markSent(_ run: inout Run, _ pictures: MarkPictures) {
        for picture in pictures.images where !run.sentMarks.contains(where: { picture.aim.isSameMark($0) }) {
            run.sentMarks.append(picture.aim)
        }
    }

    /// A step's pictures: its new marks in order, whether the connector takes pictures, the pictures held, the marks whose
    /// picture couldn't be taken and how far down the marks the captures have gone.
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
    private func notePictures(_ run: Run, _ pictures: MarkPictures, told: PictureCounts?) -> PictureCounts {
        let kept = pictures.images
        // Only a mark whose place is in the request counts: whether it still resolves in the project says nothing about what
        // went (#114 J3).
        let carried = ([run.turn.request.aim, run.ownAim] + run.steering.map(\.aim)).compactMap { $0 }.filter { $0.kind == .mark }
        func isCarried(_ aim: AgentAim) -> Bool { carried.contains { aim.isSameMark($0) } }
        let counts = PictureCounts(missing: pictures.unavailable.first(where: isCarried), pictures: kept.count,
                                   positions: pictures.marks.filter { aim in isCarried(aim) && !kept.contains { aim.isSameMark($0.aim) } }.count)
        if let missing = counts.missing, missing != told?.missing {
            provisional.append { [weak self] in self?.onPictureUnavailable?(missing) }
        }
        if pictures.capturing, pictures.marks.count > Self.maxMarkPictures, counts.positions > 0,
           counts.pictures != told?.pictures || counts.positions != told?.positions {
            provisional.append { [weak self] in self?.onPicturesCapped?(counts.pictures, counts.positions) }
        }
        return counts
    }

    /// What a request's picture notices said: the first mark without its picture, and how many pictures and positions went.
    private struct PictureCounts {
        let missing: AgentAim?
        let pictures: Int
        let positions: Int
    }

    /// The request is going out: its notices are told now (#114 I4).
    private func tellProvisional() {
        let notices = provisional
        provisional.removeAll()
        for notice in notices { notice() }
    }

    private func markImage(_ aim: AgentAim?) async -> LLMImage? {
        guard let aim, aim.kind == .mark, aim.shape?.region != nil, let markedFrame, await connector.supportsImages(),
              !stopping, !Task.isCancelled, let image = await markedFrame(aim), !stopping, !Task.isCancelled,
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

    /// The turn as its request goes out. An answer carries the question it answers; the transcript keeps the answer alone
    /// (#114 round 8).
    /// The turn as its request carries it: an answer goes with its question, and a message whose mark is no longer the run's
    /// aim carries that mark itself (#114 J3).
    private func outgoingTurn(_ run: Run) -> AgentTurn {
        var turn = run.turn
        turn.request.aim = run.ownAim.flatMap { $0 != run.turn.request.aim ? $0 : nil }
        if let question = run.question { turn.request.text = Self.answerMessage(question: question, answer: turn.request.text) }
        return turn
    }

    /// The step's request, built from the checked run with nothing awaited, so what it carries is what the check found.
    private func makeRequest(_ run: Run, digest projectDigest: JSONValue) -> LLMRequest {
        var message = outgoingTurn(run).request
        if message.styleKit == nil { message.styleKit = project.styleKit }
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
