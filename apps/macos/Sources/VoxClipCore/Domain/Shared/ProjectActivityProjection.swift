import Foundation

public enum ProjectsPanelViewMode: String, Codable, Sendable {
    case library, activity
}

public struct ProjectActivityLive: Sendable {
    public let summary: ProjectSummary
    public let isTranscribing: Bool
    public let isExporting: Bool
    public let isClaudeWorking: Bool

    public init(summary: ProjectSummary, isTranscribing: Bool = false, isExporting: Bool = false, isClaudeWorking: Bool = false) {
        self.summary = summary
        self.isTranscribing = isTranscribing
        self.isExporting = isExporting
        self.isClaudeWorking = isClaudeWorking
    }
}

public struct ProjectActivitySection: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case needsYou, inProgress, ready
    }
    public let kind: Kind
    public let rows: [ShelfReference]
}

public enum ProjectActivityProjection {
    public static func project(_ shelf: ShelfInput, summaries: [ProjectSummary], live: ProjectActivityLive? = nil,
                               files: [String: ShelfFileState] = [:]) -> [ProjectActivitySection] {
        var cache = Dictionary(summaries.map { ($0.projectID, $0) }, uniquingKeysWith: { _, latest in latest })
        let editor = live?.summary.projectID == shelf.open?.id ? live : nil
        if let editor { cache[editor.summary.projectID] = editor.summary }
        var references = shelf.open.map { [$0] } ?? []
        references += shelf.recent
        references += (shelf.groups + shelf.history).flatMap(\.members)
        var seen = Set<String>()
        var sections: [ProjectActivitySection.Kind: [ShelfReference]] = [:]
        for reference in references where seen.insert(reference.id).inserted {
            let summary = cache[reference.id]
            let current = reference.id == shelf.open?.id ? editor : nil
            let kind: ProjectActivitySection.Kind
            if files[reference.id]?.warning != nil || (summary?.pendingDecisionCount ?? 0) > 0 ||
                summary?.lastExportState == .failed || summary?.lastTranscriptionState == .failed {
                kind = .needsYou
            } else if current?.isTranscribing == true || current?.isExporting == true || current?.isClaudeWorking == true ||
                summary?.lastExportState == .unfinished || summary?.lastTranscriptionState == .unfinished {
                kind = .inProgress
            } else {
                kind = .ready
            }
            sections[kind, default: []].append(reference)
        }
        func recency(_ reference: ShelfReference) -> Date {
            guard let summary = cache[reference.id] else { return .distantPast }
            return max(summary.lastModifiedAt, summary.lastOpenedAt ?? .distantPast)
        }
        return ProjectActivitySection.Kind.allCases.compactMap { kind in
            guard let rows = sections[kind] else { return nil }
            let sorted = rows.sorted { left, right in
                let isOpen = left.id == shelf.open?.id
                if isOpen != (right.id == shelf.open?.id) { return isOpen }
                return recency(left) > recency(right)
            }
            return ProjectActivitySection(kind: kind, rows: sorted)
        }
    }
}
