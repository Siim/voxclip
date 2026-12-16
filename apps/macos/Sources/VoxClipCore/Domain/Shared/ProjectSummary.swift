import Foundation

public enum ProjectJobState: String, Codable, Sendable {
    case none, unfinished, succeeded, failed
}

public struct ProjectSummary: Codable, Equatable, Sendable {
    public let projectID: String
    public let title: String
    public let editedDurationSeconds: Double
    public let sourceDurationSeconds: Double
    public let clipCount: Int
    public let pendingDecisionCount: Int
    public var lastOpenedAt: Date?
    public let lastModifiedAt: Date
    public let lastExportState: ProjectJobState
    public let lastTranscriptionState: ProjectJobState
    public let hasAIVoice: Bool
    public let posterPath: String?

    public init(projectID: String, title: String, editedDurationSeconds: Double, sourceDurationSeconds: Double,
                clipCount: Int, pendingDecisionCount: Int, lastOpenedAt: Date? = nil, lastModifiedAt: Date,
                lastExportState: ProjectJobState, lastTranscriptionState: ProjectJobState, hasAIVoice: Bool,
                posterPath: String? = nil) {
        self.projectID = projectID
        self.title = title
        self.editedDurationSeconds = editedDurationSeconds
        self.sourceDurationSeconds = sourceDurationSeconds
        self.clipCount = clipCount
        self.pendingDecisionCount = pendingDecisionCount
        self.lastOpenedAt = lastOpenedAt
        self.lastModifiedAt = lastModifiedAt
        self.lastExportState = lastExportState
        self.lastTranscriptionState = lastTranscriptionState
        self.hasAIVoice = hasAIVoice
        self.posterPath = posterPath
    }
}
