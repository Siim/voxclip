import Foundation

public struct ProjectSummaryStore: Codable, Equatable, Sendable {
    public private(set) var projects: [String: ProjectSummary] = [:]
    public var viewMode: ProjectsPanelViewMode = .library

    public init() {}

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projects = try container.decode([String: ProjectSummary].self, forKey: .projects)
        guard projects.allSatisfy({ !$0.key.isEmpty && $0.key == $0.value.projectID }) else {
            throw DecodingError.dataCorruptedError(forKey: .projects, in: container, debugDescription: "Invalid project ID")
        }
        viewMode = (try? container.decode(ProjectsPanelViewMode.self, forKey: .viewMode)) ?? .library
    }

    public mutating func recordOpen(_ summary: ProjectSummary, at date: Date) {
        projects[summary.projectID, default: summary].lastOpenedAt = date
    }

    public mutating func recordSave(_ summary: ProjectSummary) {
        var saved = summary
        saved.lastOpenedAt = projects[summary.projectID]?.lastOpenedAt ?? summary.lastOpenedAt
        projects[summary.projectID] = saved
    }

    public mutating func recordClose(_ summary: ProjectSummary) {
        recordSave(summary)
    }

    public mutating func prune(retaining ids: Set<String>) {
        projects = projects.filter { ids.contains($0.key) }
    }
}
