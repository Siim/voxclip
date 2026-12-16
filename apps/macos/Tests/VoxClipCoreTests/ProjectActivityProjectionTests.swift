import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct ProjectActivityProjectionTests {
    private struct State: Decodable {
        let id: String
        let decisions, opened, modified: Int?
        let export, transcription: ProjectJobState?
        let working: String?

        var summary: ProjectSummary {
            ProjectSummary(projectID: id, title: id, editedDurationSeconds: 10, sourceDurationSeconds: 20,
                           clipCount: 0, pendingDecisionCount: decisions ?? 0,
                           lastOpenedAt: opened.map { Date(timeIntervalSince1970: Double($0)) },
                           lastModifiedAt: Date(timeIntervalSince1970: Double(modified ?? 0)),
                           lastExportState: export ?? .none, lastTranscriptionState: transcription ?? .none, hasAIVoice: false)
        }
    }

    private struct Vector: Decodable {
        let name: String
        let open: String?
        let recent: [String]
        let groups: [[String]]?
        let history: [String]?
        let files: [String: String]?
        let cache: [State]?
        let live: State?
        let expect: [[String]]
    }

    @Test func dispatch() throws {
        let data = try FixtureLoader.data("fixtures/project-groups/activity-cases.json")
        func reference(_ id: String) -> ShelfReference { ShelfReference(id: id, path: "\(id).voxclip") }
        func group(_ ids: [String]) -> ShelfGroupInput {
            ShelfGroupInput(id: ids.joined(), name: "", members: ids.map(reference), expanded: false)
        }
        for vector in try JSONDecoder().decode([Vector].self, from: data) {
            let shelf = ShelfInput(open: vector.open.map(reference), recent: vector.recent.map(reference), recentLimit: 1,
                                   groups: (vector.groups ?? []).map(group), history: [group(vector.history ?? [])], historyExpanded: false)
            let files = try (vector.files ?? [:]).mapValues { try #require(ShelfFileState(rawValue: $0)) }
            let live = vector.live.map { state in
                ProjectActivityLive(summary: state.summary, isTranscribing: state.working == "transcription",
                                    isExporting: state.working == "export", isClaudeWorking: state.working == "claude")
            }
            let sections = ProjectActivityProjection.project(shelf, summaries: (vector.cache ?? []).map(\.summary), live: live, files: files)
            #expect(sections.map { [$0.kind.rawValue] + $0.rows.map(\.id) } == vector.expect, "\(vector.name)")
        }
    }
}
