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

    public let state: AgentChatSession.Status
    public let turnID: String?
    public let startedAt: Date?
    public let endedAt: Date?
    public let activeStep: Step?
    public let finishedSteps: [FinishedStep]
    public let workers: [Worker]
    public private(set) var thoughtSummary = ""

    init(state: AgentChatSession.Status, turnID: String?, startedAt: Date?, endedAt: Date?, activeStep: Step?,
         finishedSteps: [FinishedStep], workers: [Worker], thoughtSummary: String = "") {
        self.state = state
        self.turnID = turnID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.activeStep = activeStep
        self.finishedSteps = finishedSteps
        self.workers = workers
        self.thoughtSummary = thoughtSummary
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
