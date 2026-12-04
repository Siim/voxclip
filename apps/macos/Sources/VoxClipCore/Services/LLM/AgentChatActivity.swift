import Foundation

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
            case planning, waitingForRateLimit(retryAt: Date), checking, done, failed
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
    public let thoughtSummary = ""
}
