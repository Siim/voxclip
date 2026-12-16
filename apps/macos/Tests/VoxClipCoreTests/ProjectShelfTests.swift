import Foundation
import Testing
@testable import VoxClipCore

/// The Projects panel's Library view (design.md §3.4): each section lists a project once and only the open project leaves Recent, its second line, its title and its
/// middle truncation, replayed from the vectors both Cores read (shared/fixtures/project-groups/shelf-cases.json).
@Suite(.offlineFixtures) struct ProjectShelfTests {
    private struct Job: Decodable { let kind: String; let fraction: Double? }
    private struct Line: Decodable { let kind: String; let text: String }
    private struct StatusCase: Decodable { let name: String; let file: String; let needsReview: Bool; let job: Job?; let meta: String; let expect: Line }
    private struct MetaCase: Decodable { let name: String; let duration: String?; let day: String?; let clips: Int?; let expect: String }
    private struct TitleCase: Decodable { let name: String; let saved: String?; let path: String?; let expect: String }
    private struct TruncateCase: Decodable { let name: String; let text: String; let limit: Int; let expect: String }
    private struct Group: Decodable { let id: String; let name: String; let expanded: Bool; let members: [ShelfReference] }
    private struct SectionExpect: Decodable, Equatable { let id: String; let count: Int; let rows: [String] }
    private struct ProjectionExpect: Decodable { let recent: [String]; let groups: [SectionExpect]; let historyCount: Int; let history: [SectionExpect] }
    private struct ProjectionCase: Decodable {
        let name: String
        let open: ShelfReference?
        let recentLimit: Int?
        let recent: [ShelfReference]
        let groups: [Group]
        let historyExpanded: Bool
        let history: [Group]
        let expect: ProjectionExpect
    }
    private struct Cases: Decodable {
        let schema: String
        let status: [StatusCase]
        let meta: [MetaCase]
        let titles: [TitleCase]
        let truncate: [TruncateCase]
        let projections: [ProjectionCase]
    }

    private func cases() throws -> Cases {
        try JSONDecoder().decode(Cases.self, from: FixtureLoader.data("fixtures/project-groups/shelf-cases.json"))
    }

    @Test func statusPrecedenceAndWords() throws {
        let cases = try cases()
        #expect(cases.schema == "voxclip-project-shelf-cases/1")
        #expect(!cases.status.isEmpty)
        for item in cases.status {
            let file = try #require(ShelfFileState(rawValue: item.file), "\(item.name)")
            let job: ShelfJob? = item.job.map { $0.kind == "exporting" ? .exporting(fraction: $0.fraction) : .transcribing(fraction: $0.fraction) }
            let line = ProjectShelf.status(file: file, needsReview: item.needsReview, job: job, meta: item.meta)
            #expect(line.kind.rawValue == item.expect.kind, "\(item.name)")
            #expect(line.text == item.expect.text, "\(item.name)")
        }
    }

    @Test func metaJoinsWhatIsKnown() throws {
        for item in try cases().meta {
            #expect(ProjectShelf.meta(duration: item.duration, day: item.day, clips: item.clips) == item.expect, "\(item.name)")
        }
    }

    @Test func titlesFallBackToTheFileName() throws {
        for item in try cases().titles {
            #expect(ProjectShelf.title(saved: item.saved, path: item.path) == item.expect, "\(item.name)")
        }
    }

    @Test func middleTruncationKeepsPrefixAndSuffix() throws {
        for item in try cases().truncate {
            #expect(ProjectShelf.middleTruncated(item.text, limit: item.limit) == item.expect, "\(item.name)")
        }
    }

    @Test func onlyTheOpenProjectLeavesRecent() throws {
        for item in try cases().projections {
            func groups(_ list: [Group]) -> [ShelfGroupInput] { list.map { ShelfGroupInput(id: $0.id, name: $0.name, members: $0.members, expanded: $0.expanded) } }
            let projection = ProjectShelf.project(ShelfInput(open: item.open, recent: item.recent, recentLimit: item.recentLimit, groups: groups(item.groups),
                                                             history: groups(item.history), historyExpanded: item.historyExpanded))
            func sections(_ list: [ShelfSection]) -> [SectionExpect] {
                list.map { SectionExpect(id: $0.id, count: $0.count, rows: $0.rows.map(\.id)) }
            }
            #expect(projection.recent.map { $0.path ?? $0.id } == item.expect.recent, "\(item.name)")
            #expect(sections(projection.groups) == item.expect.groups, "\(item.name)")
            #expect(projection.historyCount == item.expect.historyCount, "\(item.name)")
            #expect(sections(projection.history) == item.expect.history, "\(item.name)")
            #expect(projection.historyExpanded == item.historyExpanded, "\(item.name)")
        }
    }
}
