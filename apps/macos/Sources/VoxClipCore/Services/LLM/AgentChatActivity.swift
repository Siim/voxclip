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

        public init(id: String, requestID: String, scope: AgentChatScope, requestText: String, progress: String, step: Int,
                    startedAt: Date, activeStep: Step?, finishedSteps: [FinishedStep], thoughtSummary: String,
                    stopping: Bool) {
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
        /// Why a waiting request can't start while the thread needs spending approval (#112): the banner is open, or the
        /// creator chose Not Now and the row offers its own Allow.
        public enum Approval: Equatable, Sendable { case waiting, notNow }

        public let id: String
        public let request: AgentTurn.Request
        public let scope: AgentChatScope
        public let placement: AgentChatScheduler.Placement
        public let approval: Approval?

        public init(id: String, request: AgentTurn.Request, scope: AgentChatScope,
                    placement: AgentChatScheduler.Placement, approval: Approval? = nil) {
            self.id = id
            self.request = request
            self.scope = scope
            self.placement = placement
            self.approval = approval
        }
    }

    public struct PausedQuestion: Equatable, Sendable, Identifiable {
        public var id: String { turnID }
        public let turnID: String
        public let requestID: String
        public let scope: AgentChatScope
        public let question: AgentChatSession.Question
        /// The answer the creator gave, back in the question after its check failed or was cancelled.
        public let draftAnswer: AgentTurn.Request?

        public init(turnID: String, requestID: String, scope: AgentChatScope, question: AgentChatSession.Question,
                    draftAnswer: AgentTurn.Request? = nil) {
            self.turnID = turnID
            self.requestID = requestID
            self.scope = scope
            self.question = question
            self.draftAnswer = draftAnswer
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
    public let pausedQuestions: [PausedQuestion]
    /// Requests Stop all cancels: the running turns and those still checking their connector (spec/agent-chat-activity.md).
    public let stoppableRequestCount: Int
    /// The inline spending-approval banner (#112): the thread is unapproved, a check found metered billing, at least one
    /// request waits for approval, and the creator hasn't chosen Not Now.
    public let approvalBanner: AgentChatApproval?
    /// The approval the thread needs while requests wait for it, banner shown or not; each waiting row's Allow answers it.
    public let neededApproval: AgentChatApproval?

    init(state: AgentChatSession.Status, turnID: String?, startedAt: Date?, endedAt: Date?, activeStep: Step?,
         finishedSteps: [FinishedStep], workers: [Worker], thoughtSummary: String = "",
         runningTurns: [RunningTurn] = [], queuedTurns: [QueuedTurn] = [], pausedQuestions: [PausedQuestion] = [],
         stoppableRequestCount: Int = 0, approvalBanner: AgentChatApproval? = nil, neededApproval: AgentChatApproval? = nil) {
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
        self.pausedQuestions = pausedQuestions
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
