import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct ProjectSummaryStoreTests {
    private struct Cases: Decodable {
        let fallbacks: [String?]
        let seed: ProjectSummaryStore
        let saved, closed, other: ProjectSummary
        let openedAt: Date
        let retain: [String]
    }

    private func cases() throws -> Cases {
        try ProjectJSON.decoder().decode(Cases.self, from: FixtureLoader.data("fixtures/project-groups/summary-store-cases.json"))
    }

    @Test func missingOrCorruptStartsEmptyAndCanRecover() async throws {
        let vectors = try cases()
        for fallback in vectors.fallbacks {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = ProjectSummaryFile(dataDirectory: root)
            if let fallback {
                try AtomicJSON.write(Data(fallback.utf8), to: root.appendingPathComponent("project-summaries.json"))
            }
            #expect(try await file.load() == ProjectSummaryStore())
            try await file.update { $0.recordSave(vectors.other) }
            let recovered = try await file.load()
            #expect(recovered.projects == ["other": vectors.other])
            #expect(recovered.viewMode == .library)
        }
    }

    @Test func replaceAtomicallyWithoutEditingProjectOrInventingOpens() async throws {
        let vectors = try cases()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("cut.voxclip")
        let index = root.appendingPathComponent("project-summaries.json")
        let original = Data("untouched".utf8)
        try AtomicJSON.write(original, to: project)
        let file = ProjectSummaryFile(dataDirectory: root)
        try await file.update { $0 = vectors.seed }
        #expect(try await file.load() == vectors.seed)
        let first = try #require(vectors.seed.projects["cut"])
        #expect(first.posterPath == "posters/cut.jpg" && first.hasAIVoice)
        let previous = root.appendingPathComponent("previous")
        try FileManager.default.linkItem(at: index, to: previous)
        let bytes = try Data(contentsOf: index)
        try await file.update { $0.recordSave(vectors.saved) }
        #expect(try Data(contentsOf: previous) == bytes)
        var saved = vectors.saved
        saved.lastOpenedAt = first.lastOpenedAt
        #expect(try await file.load().projects["cut"] == saved)
        try await file.update { $0.recordOpen(vectors.saved, at: vectors.openedAt) }
        try await file.update { $0.recordClose(vectors.closed) }
        try await file.update { $0.recordOpen(vectors.other, at: vectors.openedAt) }
        var closed = vectors.closed
        closed.lastOpenedAt = vectors.openedAt
        var other = vectors.other
        other.lastOpenedAt = vectors.openedAt
        let reopened = try await ProjectSummaryFile(dataDirectory: root).load()
        #expect(reopened.projects == ["cut": closed, "other": other])
        #expect(reopened.viewMode == .activity)
        try await file.update {
            $0.prune(retaining: Set(vectors.retain))
            $0.viewMode = .library
        }
        let pruned = try await file.load()
        #expect(pruned.projects == ["other": other])
        #expect(pruned.viewMode == .library)
        #expect(try Data(contentsOf: project) == original)
    }
}
