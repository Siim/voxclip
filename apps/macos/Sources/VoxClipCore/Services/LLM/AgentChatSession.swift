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
    /// Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile; the
    /// composer then asks the creator to mark it again.
    public var onMarkCut: (@MainActor () -> Void)?
    /// Called when more marked messages go out in one request than it can carry pictures for; the rest go as their
    /// positions, and the composer says so.
    public var onPicturesCapped: (@MainActor () -> Void)?
    /// Called with the notice quoting accepted steers that never went out because their turn's preflight failed or the turn
    /// was stopped. They are dropped, never sent with a later turn (#114 X1).
    public var onNotSent: (@MainActor (String) -> Void)?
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
    /// Requests waiting for a turn. A steer that didn't go out before its run finished waits here with its baseline.
    private var queue: [(request: AgentTurn.Request, startsNewTurn: Bool, steer: Steer?)] = []
    private var steering: [Steer] = []
    /// The retry snapshot of a turn that parked on a question, ran out of steps, was blocked or failed.
    private var suspended: Run?
    /// The turn parked on a question that an answer resumes. Stop ends it (#114 V1).
    private var parkedTurnID: String?
    /// What the turn that can still publish last saw of its rows, and the notes it owes the creator (#114).
    private var publication: Publication?

    /// An accepted steer and its aimed row's decision as it was then. The steered revision is checked against it: a row
    /// kept, chosen or undone meanwhile makes the revision stale (#114 V3).
    struct Steer {
        var request: AgentTurn.Request
        var baseline: AgentTurns.RowDecision?
    }

    /// The creator's choice wins at a turn's publish (#114). `baselines` holds each of the turn's rows as the turn last saw
    /// it (when it resumed, or after its own last save of the row); a row whose decision differs at the next save is the
    /// creator's, and it is written as they left it. `notes` are the lines the turn shows the creator about that.
    struct Publication {
        let turnID: String
        var baselines: [String: AgentTurns.RowDecision] = [:]
        var notes: [String] = []
    }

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
        var asked = false
        /// The marks whose pictures already went out in this run; a steer with a new mark sends its own (ADR-R48).
        var sentMarks: [AgentAim] = []
        /// The marks on the messages going out with the next request, in order: the turn's own, then each steer's.
        var outgoingMarks: [AgentAim] = []
        /// The aimed row's decision as it was when the turn (or its latest steer) took aim. A revision of a row kept,
        /// chosen or undone since then is stale (#114 T4).
        var aimBaseline: AgentTurns.RowDecision?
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

    public func send(_ request: AgentTurn.Request, startsNewTurn: Bool = false, onAccepted: () -> Void = {}) async {
        guard !Task.isCancelled else { return }
        if !active, case .question = status {
            if startsNewTurn || request.skill != nil || request.styleKit != nil {
                guard stopWaitingTurn() else { return }
            } else if suspended != nil {
                await resume(with: request)
                return
            }
        }
        queue.append((request, startsNewTurn, nil))
        onAccepted()
        await drain()
    }

    private func stopWaitingTurn(status: Status = .idle) -> Bool {
        if var last = project.agentThread?.turns.last, last.id == suspended?.turn.id, last.state == .running {
            last.state = .stopped
            do { try save(last) }
            catch { setStatus(.failed("Couldn't save the chat turn. The project and paid output are intact.")); return false }
        }
        suspended = nil
        setStatus(status)
        return true
    }

    public func steer(_ request: AgentTurn.Request) async {
        if active && !stopping { accept(steer: request) }
        else { await send(request) }
    }

    /// Records the steer's aimed row now, while the creator can still act on it, not when the steer goes out (#114 V3).
    private func accept(steer request: AgentTurn.Request) {
        steering.append(.init(request: request, baseline: AgentTurns.RowDecision(aim: request.aim, in: project)))
    }

    /// Drops the accepted steers that never went out, because their turn's preflight failed or the turn was stopped, and
    /// quotes them once. They never go out with a later turn (#114 X1).
    private func dropUnsent(_ waiting: [AgentTurn.Request] = []) {
        let texts = (waiting + steering.map(\.request)).map(\.text)
        steering.removeAll()
        guard !texts.isEmpty else { return }
        onNotSent?(Self.notSentNotice(texts))
    }

    /// The notice for dropped steers: “Not sent: “…””, quoting each in order (#114 X1).
    public nonisolated static func notSentNotice(_ texts: [String]) -> String {
        "Not sent: " + texts.map { "“\($0)”" }.joined(separator: ", ")
    }

    public func stop() {
        guard active else {
            // Stop on a parked question ends the turn, keeping its transcript. Steers that were waiting for it are dropped
            // and quoted (#114 V1, X1).
            guard parkedTurnID != nil else { return }
            let waiting = queue.compactMap { $0.steer?.request }
            queue.removeAll { $0.steer != nil }
            dropUnsent(waiting)
            _ = stopWaitingTurn(status: .stopped)
            return
        }
        stopping = true
        activeHarness?.stop()
        harnessTask?.cancel()
    }

    public func respond(to approval: AgentChatApproval, allow: Bool) async {
        guard !active, status == .approvalRequired(approval), approval.threadID == threadID else { return }
        setStatus(.idle)
        guard allow else {
            let waiting = queue.compactMap { $0.steer?.request }
            queue.removeAll()
            dropUnsent(waiting)
            suspended = nil
            return
        }
        keyApprovedThreads.insert(approval.threadID)
        if suspended != nil { await resume() } else { await drain() }
    }

    public func resume(with answer: AgentTurn.Request? = nil) async {
        guard !active, let parked = suspended, project.agentThread?.turns.last?.id == parked.turn.id else { return }
        if case .question = status, answer == nil { return }
        if let answer { accept(steer: answer) }
        active = true; stopping = false
        if let blocker = await preflight() { dropUnsent(); setStatus(blocker); active = false; return }
        // The live thread after the preflight: the creator may have kept, chosen or undone rows while it waited, so nothing
        // read before it is written back (#114 X2). The aim's stale baseline stays the one the run held at Resume.
        guard var thread = project.agentThread, let current = thread.turns.last, current.id == parked.turn.id else {
            dropUnsent(); active = false; return
        }
        var run = parked
        suspended = nil
        run.turn = current
        run.turn.state = .running
        thread.turns[thread.turns.count - 1].state = .running
        project.agentThread = thread
        let notes = [AgentTurns.revisionNotApplied, AgentTurns.updateNotApplied]
        publication = Publication(turnID: current.id, baselines: AgentTurns.RowDecision.rows(of: run.turn),
                                  notes: (current.check?.lines ?? []).filter { notes.contains($0) })
        await execute(run)
        active = false
        await drain()
    }

    private func drain() async {
        guard !active else { return }
        active = true
        defer { active = false }
        while !queue.isEmpty {
            if case .question = status {
                guard queue.contains(where: { $0.startsNewTurn }), stopWaitingTurn() else { break }
            }
            if case .approvalRequired = status { break }
            suspended = nil; stopping = false
            let blocker = await preflight()
            if stopping || Task.isCancelled {
                let head = queue.removeFirst()
                dropUnsent(head.steer == nil ? [] : [head.request])
                setPreflightStatus(.stopped)
                break
            }
            if let blocker {
                // A turn that can't start sends none of the steers accepted for it (#114 X1).
                if case .approvalRequired = blocker { dropUnsent() } else {
                    let head = queue.removeFirst()
                    dropUnsent(head.steer == nil ? [] : [head.request])
                }
                setPreflightStatus(blocker)
                break
            }
            let next = queue.removeFirst()
            var request = outgoing(next.request)
            if request.aim == nil { request.aim = .clip(openClipID) }
            let turns = project.agentThread?.turns ?? []
            let ordinal = (turns.compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1
            let turn = AgentTurn(id: "t\(ordinal)", createdAt: now(), request: request, connector: connector.id.rawValue, model: model)
            var run = Run(turn: turn, range: AgentAimBounds.resolveRange(request.aim, project: project))
            // A steer that waited here keeps the baseline it took when it was accepted (#114 V3).
            run.aimBaseline = next.steer.map(\.baseline) ?? AgentTurns.RowDecision(aim: request.aim, in: project)
            publication = Publication(turnID: turn.id)
            await execute(run)
        }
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
            // A stopped turn, or one whose preflight failed, sends none of its waiting steers on (#114 X1).
            if dropsUnsent || stopping || Task.isCancelled { dropUnsent() }
            else if !steering.isEmpty { queue.insert(contentsOf: steering.map { ($0.request, false, $0) }, at: 0) }
            steering.removeAll()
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
        do {
            if !harness { try save(run.turn) }
            var index = 0
            var badReply = false
            while index < stepBudget || run.feedback != nil && run.didMatchRetry {
                if stopping || Task.isCancelled { break }
                if index > 0, let blocker = await preflight() {
                    dropsUnsent = true
                    try finish(&run, status: blocker, resumable: true)
                    return
                }
                try retarget(&run)
                let steers = steering.map { outgoing($0.request) }
                steering.removeAll()
                run.steering += steers
                run.outgoingMarks += steers.compactMap(\.aim).filter { $0.kind == .mark }
                let activeStep = index + 1
                setStatus(.running(run.turn.summary, step: activeStep))
                var expectedProposalInputs = project
                guard !stopping, !Task.isCancelled else { break }
                let reply: AgentChatReply
                do {
                    let raw: RawCompletion
                    if harness { raw = try await completeHarness(&run) }
                    else {
                        var marked = await newMarkImages(&run)
                        guard !stopping, !Task.isCancelled else { break }
                        raw = try await complete {
                            self.recheckMarks(&run, pictures: &marked)
                            var request = await self.makeRequest(run)
                            if !marked.isEmpty { request.images = marked.map(\.image) }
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
                if let question = reply.question, !run.asked, mode != .claude {
                    run.asked = true
                    try finish(&run, status: .question(question), resumable: true)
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
                // The explicitly checked clip, unless a later step removed it: then check a clip that still exists.
                let liveIDs = Set(project.edits.clips.map(\.id))
                let checkedClip = (run.checkedInput?.clipID).flatMap { liveIDs.contains($0) ? $0 : nil }
                let openClip = [openClipID, project.edits.activeClipId].compactMap { $0 }.first { liveIDs.contains($0) }
                if let clip = checkedClip ?? openClip ?? project.edits.clips.first?.id {
                    let explicitTargets = run.checkedInput?.targets ?? []
                    let names = explicitTargets + TimelineCheck.namedPlatforms(in: run.turn.request.text)
                        .filter { !explicitTargets.contains($0) }
                    let input = CheckInput(project: project, clipID: clip, targets: names, turnID: run.turn.id)
                    if run.turn.check == nil || run.checkedInput != input {
                        let result = try? await check?(project, clip, names)
                        if stopping || Task.isCancelled { break }
                        run.turn.check = Self.readCheck(result
                            ?? HarnessTools.timelineCheck(project: project, clipID: clip, names: names, shared: shared, projectURL: projectURL))
                    }
                } else {
                    run.turn.check = nil
                }
                if let mismatch { appendCheck("Claude said it added \(mismatch), but nothing changed there.", to: &run.turn) }
                if let refusal = run.refusal { appendCheck("Couldn't make this change: \(refusal)", to: &run.turn) }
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

    private enum HarnessFailure: Error { case toolDiscovery }

    private final class HarnessRun {
        var run: Run
        var snapshot: Project
        var closed = false

        init(_ run: Run, project: Project) { self.run = run; snapshot = project }
    }

    private func completeHarness(_ run: inout Run) async throws -> RawCompletion {
        var marked = await newMarkImages(&run)
        recheckMarks(&run, pictures: &marked)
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
        guard !stopping else { throw LLMError.cancelled }
        let aim = aimContext(run)
        var request = LLMRequest(feature: .agentChat, system: prompt.harnessSystem,
            instruction: prompt.harnessInstruction(turn: run.turn, thread: history(excluding: run.turn.id), aim: aim, steering: run.steering.map(AgentChatPrompt.json),
                                                   reviewLevel: reviewLevel, claude: mode == .claude, recordingNotes: notesBlock(run.turn.request, aim: aim),
                                                   projectKit: project.styleKit, learnings: learningsBlock(run.turn)),
            schemaName: "agent_turn", schema: prompt.harnessSchema, maxOutputTokens: 4096, effort: effort,
            timeout: .seconds(120), tag: "agent-chat-session-v1")
        request.agentChatKeyApproved = keyApprovedThreads.contains(threadID)
        request.harnessConnection = host.connection
        if !marked.isEmpty { request.images = marked.map(\.image) }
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
    private func complete(_ build: () async -> LLMRequest) async throws -> RawCompletion {
        activeStep = .init(ordinal: 0, kind: nil, labelKey: "connector", targetClipID: nil, startedAt: now())
        onChange?()
        defer { activeStep = nil; onChange?() }
        let retries = [2, 8, 30]
        for seconds in retries {
            do { return try await sendWithThoughts(await build()) }
            catch let error as LLMError where error == .network || error == .timeout {
                guard !stopping, !Task.isCancelled else { throw CancellationError() }
                try await delay(.seconds(seconds))
                guard !stopping, !Task.isCancelled else { throw CancellationError() }
            }
        }
        return try await sendWithThoughts(await build())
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

    private func finish(_ run: inout Run, status outcome: Status, resumable: Bool = false) throws {
        switch outcome {
        case .finished:
            run.turn.completedAt = now()
            run.turn.state = mode == .claude || run.turn.changes.isEmpty && run.turn.offers.isEmpty ? .kept : .pending
        case .question:
            run.turn.state = run.turn.changes.isEmpty ? .running : .pending
        case .failed, .modelUnavailable:
            run.turn.state = run.turn.changes.isEmpty ? .failed : .partial
        default:
            run.turn.state = .stopped
        }
        try save(run.turn)
        if resumable { suspended = run }
        if case .question = outcome { parkedTurnID = run.turn.id }
        setStatus(outcome)
    }

    @discardableResult
    func save(_ turn: AgentTurn, in candidate: Project? = nil, appliedProposal: Bool = false) throws -> Project? {
        var basis = candidate ?? project
        let thread = basis.agentThread ?? AgentThread(id: "agent-\(project.id)", mode: mode)
        var checkpoint = turn
        var publishing = publication?.turnID == turn.id ? publication : nil
        if let current = thread.turns.last, current.id == turn.id {
            checkpoint.events = current.events
            let currentOffers = Dictionary(uniqueKeysWithValues: current.offers.map { ($0.id, $0) })
            checkpoint.offers = turn.offers.map { currentOffers[$0.id] ?? $0 }
            // The creator's choice wins (#114): a row they kept, chose or undid since this turn last saw it is written as
            // they left it. The compare and the write below run on the main actor with no await between them, so no
            // creator action can land in between.
            if var next = publishing {
                let published = AgentTurns.publishing(checkpoint, over: current, baselines: next.baselines)
                checkpoint = published.turn
                if !published.leftAlone.isEmpty, !next.notes.contains(AgentTurns.updateNotApplied) {
                    next.notes.append(AgentTurns.updateNotApplied)
                }
                publishing = next
            }
        }
        for note in publishing?.notes ?? [] where checkpoint.check?.lines.contains(note) != true { appendCheck(note, to: &checkpoint) }
        basis.agentThread = thread
        let previous = project
        let next = try AgentTurns.record(checkpoint, in: basis, threadId: thread.id)
        project = next
        let saved: Project?
        if appliedProposal, let saveProposal { saved = saveProposal(next) } else { saved = next }
        if project == next { project = saved ?? previous }
        if var publishing, let written = saved?.agentThread?.turns.last, written.id == turn.id {
            publishing.baselines = AgentTurns.RowDecision.rows(of: written)
            publication = publishing
        }
        onChange?()
        return saved
    }

    /// Adds a line the turn shows the creator about their choice winning, once (#114).
    func noteForCreator(_ note: String) {
        guard var current = publication, !current.notes.contains(note) else { return }
        current.notes.append(note)
        publication = current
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
        if case .question = value {} else { parkedTurnID = nil }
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

    func retarget(_ run: inout Run, publish: Bool = true) throws {
        guard let steered = steering.last(where: { $0.request.aim != nil }), let requested = steered.request.aim else { return }
        let aim = sendable(requested)
        guard aim != run.turn.request.aim else { return }
        run.turn.request.aim = aim
        run.range = AgentAimBounds.resolveRange(aim, project: project)
        // The row as it was when the steer was accepted: one kept, chosen or undone since makes the revision stale (#114 V3).
        run.aimBaseline = steered.baseline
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
        run.range?.context ?? AgentAimContext.build(run.turn.request.aim ?? .clip(openClipID), project: project)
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
    private func newMarkImages(_ run: inout Run) async -> [(aim: AgentAim, image: LLMImage)] {
        var marks: [AgentAim] = []
        for aim in run.outgoingMarks where !run.sentMarks.contains(where: { aim.isSameMark($0) }) && !marks.contains(where: { aim.isSameMark($0) }) {
            marks.append(aim)
        }
        run.outgoingMarks = []
        guard !marks.isEmpty else { return [] }
        var images: [(aim: AgentAim, image: LLMImage)] = []
        for aim in marks.prefix(Self.maxMarkPictures) where sendable(aim).kind == .mark {
            if let image = await markImage(aim) { images.append((aim, image)) }
        }
        // Only a mark whose picture goes out counts as sent: one past the cap sends its picture when it is steered again.
        run.sentMarks += images.map(\.aim)
        if marks.count > Self.maxMarkPictures { onPicturesCapped?() }
        return images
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

    private func makeRequest(_ run: Run) async -> LLMRequest {
        var message = run.turn.request
        if message.styleKit == nil { message.styleKit = project.styleKit }
        let projectDigest = await digest()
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
