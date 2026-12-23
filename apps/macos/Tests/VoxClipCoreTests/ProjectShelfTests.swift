import Foundation
import Testing
@testable import VoxClipCore

/// The Projects panel's Library view (design.md §3.4): each section lists a project once and only the open project leaves Recent, its second line, its title and its
/// middle truncation, replayed from the vectors both Cores read (shared/fixtures/project-groups/shelf-cases.json).
@Suite(.offlineFixtures) struct ProjectShelfTests {
    private typealias Object = [String: Any]
    private func vectors(_ name: String, suites: [String]) throws -> Object {
        let data = try FixtureLoader.data("fixtures/project-groups/\(name)-cases.json")
        let root = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        try #require(root["schema"] as? String == "voxclip-project-\(name)-cases/1")
        for suite in suites {
            let rows = try #require(root[suite] as? [Object])
            let names = rows.compactMap { $0["name"] as? String }
            try #require(!rows.isEmpty && Set(names).count == rows.count)
        }
        return root
    }

    @Test func filterVectors() throws {
        let root = try vectors("filter", suites: ["queries", "sessions"])
        let files = root["files"] as! [String: Object]
        let groups = root["groups"] as! [Object]
        let order = (root["recent"] as! [String]) + (groups + (root["history"] as! [Object])).flatMap { $0["members"] as! [String] }
        let entries = order.map { key in
            ShelfCandidate(id: files[key]!["id"] as? String, path: files[key]!["path"] as? String, title: files[key]!["title"] as? String)
        }
        let manual = groups.map { group in
            ShelfMembership(id: group["id"] as! String, name: group["name"] as! String, ids: (group["members"] as! [String]).map { files[$0]!["id"] as! String })
        }
        let hits = root["hits"] as! [String: Object]
        for row in root["queries"] as! [Object] {
            let results = ShelfSearch.match(row["query"] as! String, entries, manual)
            let actual: [Object] = results.map { ["file": order[$0.index], "groups": $0.groups, "secondary": $0.secondary as Any? ?? NSNull()] }
            let expected = (row["expect"] as! [String]).map { hits[$0]! }
            #expect(NSArray(array: actual).isEqual(to: expected), "\(row)")
        }
        for row in root["sessions"] as! [Object] {
            var session = ShelfFilterSession<NSDictionary>()
            let state = root["state"] as! NSDictionary
            _ = session.update(row["enter"] as! String, bookmark: state)
            _ = session.update(row["then"] as! String, bookmark: ["focus": row["focus"]!])
            let exit = row["exit"] as! String
            let restored = session.update(["clear", "escape"].contains(exit) ? "" : exit, bookmark: [:])
            #expect(restored == state && session.query.isEmpty, "\(row)")
        }
    }

    @Test func recoveryVectors() throws {
        let root = try vectors("recovery", suites: ["probes", "parents", "locate", "remove", "union"])
        var probes = [String: ShelfDiagnosis]()
        for row in root["probes"] as! [Object] {
            let input = (row["probe"] as! [Any]).map { $0 as? String }
            let result = ShelfDiagnosis(read: input[0], decode: input[1], media: input[2])
            probes[row["name"] as! String] = result
            let values: [Any] = [result.state, result.cause as Any? ?? NSNull(), result.warning as Any? ?? NSNull(), result.action, result.action == "repair", result.action == "open"]
            #expect(NSArray(array: values).isEqual(row["expect"]), "\(row)")
        }
        for row in root["union"] as! [Object] {
            let items = (row["sources"] as! [[String]]).flatMap { $0 }.map { probes[$0]! }
            #expect(ShelfDiagnosis.library(items) == row["expect"] as? String, "\(row)")
        }
        for row in root["parents"] as! [Object] {
            let result = ShelfRecovery.parent(row["path"] as? String, root: row["root"] as? String, reachable: (row["reachable"] as! [String]).contains)
            #expect(result.path == row["expect"] as? String && result.reason == row["reason"] as? String, "\(row)")
            // What a read that found no file means there.
            if let read = row["read"] as? String { #expect(ShelfRecovery.notFound(parent: result.path) == read, "\(row)") }
        }
        let refs = (root["refs"] as! [String: [Any]]).mapValues { ShelfReference(id: $0[0] as! String, path: $0[1] as? String) }
        let stores = (root["stores"] as! [String: [String: [String]]]).mapValues { store in store.mapValues { keys in keys.map { refs[$0]! } } }
        for row in root["locate"] as! [Object] {
            var current = stores["base"]!
            let candidate = row["candidate"] as? [Any]
            let error = ShelfRecovery.locate(&current, source: row["from"] as! String, target: refs[row["target"] as! String]!, path: candidate?[0] as? String, decodedID: candidate?[2] as? String)
            #expect(current == stores[row["expect"] as! String] && error == row["error"] as? String, "\(row)")
        }
        for row in root["remove"] as! [Object] {
            var current = stores["base"]!
            let undo = try #require(ShelfRecovery.remove(&current, source: row["from"] as! String, target: refs[row["target"] as! String]!, title: "Small Hours", group: "Field recordings"))
            let expected = (row["remaining"] as! [[String]]).map { keys in keys.map { refs[$0]! } }
            #expect(["recent", "imports", "g1", "g2"].map { current[$0]! } == expected, "\(row)")
            #expect(undo.label == row["label"] as? String && undo.notice == row["notice"] as? String)
            undo.restore(&current)
            #expect(current == stores[row["undo"] as! String])
        }
    }

    @Test func memberClickUndoAndDateVectors() throws {
        let root = try vectors("recovery", suites: ["members", "clicks", "undos", "dates"])
        let refs = (root["refs"] as! [String: [Any]]).mapValues { ShelfReference(id: $0[0] as! String, path: $0[1] as? String) }
        func stores(_ item: Any?) -> ShelfRecovery.Stores? { (item as? [String: [String]])?.mapValues { keys in keys.map { refs[$0]! } } }
        for row in root["members"] as! [Object] {
            let read = row["read"] as! [Any]
            let path = ShelfRecovery.verifiedPath(refs[row["member"] as! String]!, read: read[0] as! String, foundID: read[1] as? String,
                                                  verified: (row["verified"] as! [String]).map { refs[$0]! })
            #expect(path == row["expect"] as? String, "\(row)")
        }
        for row in root["clicks"] as! [Object] {
            let read = row["read"] as! [Any]
            let step = ShelfRecovery.opening(read[0] as! String, foundID: read[1] as? String, expectedID: row["expected"] as? String, member: row["member"] as! Bool)
            #expect(step == row["expect"] as? String, "\(row)")
        }
        for row in root["undos"] as! [Object] {
            var current = try #require(stores(row["current"]))
            let expected = stores(row["expect"])
            let undone = ShelfRecovery.undo(&current, before: stores(row["before"])!, after: stores(row["after"])!)
            #expect(undone == (expected != nil) && current == expected ?? stores(row["current"]), "\(row)")
        }
        for row in root["dates"] as! [Object] {
            func history(_ key: String) -> RecentOpenHistory { RecentOpenHistory(JSONValue.object((row[key] as! [String: String]).mapValues(JSONValue.string))) }
            let opened = history("opened"), before = row["before"] as! [String], after = row["after"] as! [String]
            var dates = opened
            dates.follow(from: before, to: after)
            #expect(dates == history("expect"), "\(row)")
            dates.restore(opened, paths: before + after)
            #expect(dates == opened, "\(row)")
        }
    }

    @Test func splitterVectors() throws {
        let root = try vectors("splitter-rail", suites: ["cases"])
        let key = "ui.layout.explorerWidth"
        for row in root["cases"] as! [Object] {
            var saved = row["settings"] as! Object
            var layout = ShelfDock()
            for step in row["steps"] as! [Object] {
                if step["load"] != nil || step["reload"] != nil { layout = ShelfDock(saved[key] as? Double) }
                if let drag = step["drag"] as? Double { saved[key] = layout.commit(drag) }
                let width = (step["load"] ?? step["reload"] ?? step["resize"]) as? Double
                layout.measure(width, home: row["surface"] as? String == "home")
                let actual: [Any] = [layout.width, layout.rail, layout.autoClose, layout.occupied, layout.enabled]
                #expect(NSArray(array: actual).isEqual(step["expect"]), "\(row) \(step)")
            }
            #expect(NSDictionary(dictionary: saved).isEqual(row["saved"]))
        }
    }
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
