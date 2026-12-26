import Foundation
import Synchronization

public struct AgentChatActivity: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public let ordinal: Int
        public let kind: HarnessTool?
        public let labelKey: String
        public let targetClipID: String?
        public let startedAt: Date
    }

    public struct FinishedStep: Equatable, Sendable {
        public let step: Step
        public let endedAt: Date
    }

    public struct Worker: Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case planning, waitingForRateLimit(retryAt: Date), checking, applying, done, failed
        }

        public let id: String
        public let clipNumber: Int
        public let state: State
        public let startedAt: Date
        public let endedAt: Date?
    }

    public struct RunningTurn: Equatable, Sendable, Identifiable {
        public let id: String
        public let requestID: String
        public let scope: AgentChatScope
        public let requestText: String
        public let progress: String
        public let step: Int
        public let startedAt: Date
        public let activeStep: Step?
        public let finishedSteps: [FinishedStep]
        public let thoughtSummary: String
        public let stopping: Bool
        /// Where a directing run is (scene plan package 5, step 4); nil for any other run.
        public let scenePhase: AgentScenePhase?

        public init(id: String, requestID: String, scope: AgentChatScope, requestText: String, progress: String, step: Int,
                    startedAt: Date, activeStep: Step?, finishedSteps: [FinishedStep], thoughtSummary: String,
                    stopping: Bool, scenePhase: AgentScenePhase? = nil) {
            self.scenePhase = scenePhase
            self.id = id
            self.requestID = requestID
            self.scope = scope
            self.requestText = requestText
            self.progress = progress
            self.step = step
            self.startedAt = startedAt
            self.activeStep = activeStep
            self.finishedSteps = finishedSteps
            self.thoughtSummary = thoughtSummary
            self.stopping = stopping
        }
    }

    public struct QueuedTurn: Equatable, Sendable, Identifiable {
        public let id: String
        public let request: AgentTurn.Request
        public let scope: AgentChatScope
        public let placement: AgentChatScheduler.Placement

        public init(id: String, request: AgentTurn.Request, scope: AgentChatScope,
                    placement: AgentChatScheduler.Placement) {
            self.id = id
            self.request = request
            self.scope = scope
            self.placement = placement
        }
    }

    /// A question a finished turn ended with that is still open (#114, #112): no later turn other than a queued one overlaps
    /// its scope (its clip, or the full take). Derived from the project.
    public struct OpenQuestion: Equatable, Sendable, Identifiable {
        public var id: String { turnID }
        public let turn: AgentChatSession.TurnKey
        public let turnID: String
        public let scope: AgentChatScope
        public let question: AgentChatSession.Question

        public init(turn: AgentChatSession.TurnKey, scope: AgentChatScope, question: AgentChatSession.Question) {
            self.turn = turn
            self.turnID = turn.id
            self.scope = scope
            self.question = question
        }
    }

    public let state: AgentChatSession.Status
    public let turnID: String?
    public let startedAt: Date?
    public let endedAt: Date?
    public let activeStep: Step?
    public let finishedSteps: [FinishedStep]
    public let workers: [Worker]
    public private(set) var thoughtSummary = ""
    public let runningTurns: [RunningTurn]
    public let queuedTurns: [QueuedTurn]
    public let openQuestions: [OpenQuestion]
    /// Requests Stop all cancels: the running turns and those still checking their connector (spec/agent-chat-activity.md).
    public let stoppableRequestCount: Int
    /// The inline spending-approval banner (#112): a check found metered billing on this unapproved thread, work waits for
    /// it, and the creator hasn't chosen Not Now.
    public let approvalBanner: AgentChatApproval?
    /// The approval the thread needs while work waits for it. Not Now ends the hold, so this is always the banner's;
    /// the saved queue then waits for Run on (#112).
    public let neededApproval: AgentChatApproval?
    /// Where each question's own answer works while it runs, by the question's turn (r22 B5). It is part of the snapshot, so
    /// a card that names it redraws when the answer finishes, stops or is refused (r23 C3).
    public let answeringScopes: [AgentChatSession.TurnKey: AgentChatScope]

    init(state: AgentChatSession.Status, turnID: String?, startedAt: Date?, endedAt: Date?, activeStep: Step?,
         finishedSteps: [FinishedStep], workers: [Worker], thoughtSummary: String = "",
         runningTurns: [RunningTurn] = [], queuedTurns: [QueuedTurn] = [], openQuestions: [OpenQuestion] = [],
         stoppableRequestCount: Int = 0, approvalBanner: AgentChatApproval? = nil, neededApproval: AgentChatApproval? = nil,
         answeringScopes: [AgentChatSession.TurnKey: AgentChatScope] = [:]) {
        self.answeringScopes = answeringScopes
        self.approvalBanner = approvalBanner
        self.neededApproval = neededApproval
        self.state = state
        self.turnID = turnID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.activeStep = activeStep
        self.finishedSteps = finishedSteps
        self.workers = workers
        self.thoughtSummary = thoughtSummary
        self.runningTurns = runningTurns
        self.queuedTurns = queuedTurns
        self.openQuestions = openQuestions
        self.stoppableRequestCount = max(stoppableRequestCount, runningTurns.count)
    }

    public static func idle(workers: [Worker] = []) -> Self {
        .init(state: .idle, turnID: nil, startedAt: nil, endedAt: nil, activeStep: nil, finishedSteps: [], workers: workers)
    }
}

public final class AgentChatWorkers: Sendable {
    private struct Series: Sendable {
        var id: UUID?
        var clipIDs: [String] = []
        var workers: [Int: AgentChatActivity.Worker] = [:]
        var enqueueSnapshot: (@Sendable ([AgentChatActivity.Worker]) -> Void)?

        var snapshot: [AgentChatActivity.Worker] { workers.values.sorted { $0.clipNumber < $1.clipNumber } }
    }

    private let series = Mutex(Series())

    public init() {}

    public var snapshot: [AgentChatActivity.Worker] {
        series.withLock { $0.snapshot }
    }

    public func begin(clipIDs: [String], enqueueSnapshot: (@Sendable ([AgentChatActivity.Worker]) -> Void)? = nil) -> UUID {
        let id = UUID()
        series.withLock {
            $0 = Series(id: id, clipIDs: clipIDs, enqueueSnapshot: enqueueSnapshot)
            $0.enqueueSnapshot?([])
        }
        return id
    }

    public func report(_ progress: ClipAutopilotProgress, in id: UUID, at: Date = Date()) {
        let update: (Int, AgentChatActivity.Worker.State) = switch progress {
        case .planning(let clip, _): (clip, .planning)
        case .waitingForRateLimit(let clip, let seconds): (clip, .waitingForRateLimit(retryAt: at.addingTimeInterval(Double(seconds))))
        case .checking(let clip): (clip, .checking)
        case .planned(let clip, _), .ready(let clip, _, _): (clip, .applying)
        case .failed(let clip, _): (clip, .failed)
        default: (-1, .planning)
        }
        let (clip, state) = update
        updateWorker(clip, state: state, in: id, at: at)
    }

    public func finishApplying(clip: Int, succeeded: Bool, in id: UUID, at: Date = Date()) {
        updateWorker(clip, state: succeeded ? .done : .failed, in: id, at: at)
    }

    private func updateWorker(_ clip: Int, state: AgentChatActivity.Worker.State, in id: UUID, at: Date) {
        series.withLock { series in
            guard series.id == id, series.clipIDs.indices.contains(clip), series.workers[clip]?.endedAt == nil else { return }
            let worker = AgentChatActivity.Worker(id: series.clipIDs[clip], clipNumber: clip + 1, state: state,
                startedAt: series.workers[clip]?.startedAt ?? at, endedAt: state == .done || state == .failed ? at : nil)
            guard series.workers[clip] != worker else { return }
            series.workers[clip] = worker
            series.enqueueSnapshot?(series.snapshot)
        }
    }

    public func finish(_ id: UUID, at: Date = Date()) {
        series.withLock { series in
            guard series.id == id else { return }
            series.id = nil
            defer { series.enqueueSnapshot = nil }
            guard series.workers.values.contains(where: { $0.endedAt == nil }) else { return }
            series.workers = series.workers.mapValues { worker in
                worker.endedAt != nil ? worker : .init(id: worker.id, clipNumber: worker.clipNumber, state: .failed,
                    startedAt: worker.startedAt, endedAt: at)
            }
            series.enqueueSnapshot?(series.snapshot)
        }
    }
}
