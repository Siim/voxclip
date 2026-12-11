import Foundation
import Testing
import VoxClipCore
import VoxClipTestSupport

@Suite(.offlineFixtures) struct SkillLibraryTests {
    @Test func resolvesBoundSkills() throws {
        struct Vector: Decodable {
            let runs: [String]
            let shipped: [String: String]
            let cases: [Example]
        }
        struct Example: Decodable {
            let creator: [String: String]
            let preferences: [String: SkillLibrary.Preference]?
            let action: String
            let preferred: String?
            let text: String?
            let fallback: Bool
            let notice: String?
            let invalid: String?
        }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/bindings.json")
        #expect(Set(SkillLibrary.Run.allCases.map(\.rawValue)) == Set(vector.runs))
        for example in vector.cases {
            let library = SkillLibrary(shipped: vector.shipped, creator: example.creator, preferences: example.preferences ?? [:])
            let binding = SkillLibrary.Run(rawValue: example.action).flatMap {
                library.binding(for: $0, preferred: example.preferred)
            }
            #expect(binding?.skill.text == example.text)
            #expect((binding?.notice != nil) == example.fallback)
            if let notice = example.notice { #expect(binding?.notice == notice) }
            if let invalid = example.invalid {
                let entry = try #require(library.entries.first { $0.name == invalid })
                #expect(entry.reason != nil)
            }
        }
    }

    @Test func recoversInterruptedSavesAtTheCommitPoint() throws {
        struct Vector: Decodable {
            struct Crash: Decodable { let afterStep: Int; let committed: Bool }
            let own: String
            let retained: Int
            let saveRecovery: [Crash]
        }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        for crash in vector.saveRecovery {
            let files = FileManager.default
            let root = files.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? files.removeItem(at: root) }
            let store = SkillEditorStore(shared: root.appending(path: "shared"), data: root)
            let name = try store.save(vector.own, creating: true)
            for revision in 1...vector.retained { try store.save(vector.own + "Beat \(revision).\n", editing: name) }
            let folder = root.appending(path: "skills/\(name)")
            let file = folder.appending(path: "SKILL.md")
            let versions = folder.appending(path: "versions")
            let previous = try String(contentsOf: file, encoding: .utf8)
            let next = vector.own + "New beat.\n"
            let version = vector.retained + 1
            let pending = versions.appending(path: ".pending-\(version).tmp")
            try files.moveItem(at: versions.appending(path: "1.md"), to: versions.appending(path: ".retired-1.tmp"))
            if crash.afterStep >= 2 { try previous.write(to: pending, atomically: true, encoding: .utf8) }
            if crash.afterStep >= 3 { try next.write(to: file, atomically: true, encoding: .utf8) }
            if crash.afterStep >= 4 { try files.moveItem(at: pending, to: versions.appending(path: "\(version).md")) }

            let history = try store.history(name)
            let newest = crash.committed ? version : vector.retained
            #expect(history.map(\.number) == (0..<vector.retained).map { newest - $0 }, "Step \(crash.afterStep)")
            #expect(history.first?.markdown == vector.own + "Beat \(newest - 1).\n")
            #expect(try String(contentsOf: file, encoding: .utf8) == (crash.committed ? next : previous))
            #expect(try files.contentsOfDirectory(atPath: versions.path).count == vector.retained)
        }
    }

    @Test func failedSaveKeepsTheCurrentSkillAndItsHistory() throws {
        struct Vector: Decodable { let own: String; let retained: Int; let failedSaveSuffix: String }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillEditorStore(shared: root.appending(path: "shared"), data: root)
        let name = try store.save(vector.own, creating: true)
        for revision in 1...vector.retained { try store.save(vector.own + "Beat \(revision).\n", editing: name) }
        let file = root.appending(path: "skills/\(name)/SKILL.md")
        let current = try String(contentsOf: file, encoding: .utf8)
        let history = try store.history(name)
        try #require(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(file.path, 0) }
        #expect(throws: (any Error).self) { try store.save(vector.own + vector.failedSaveSuffix, editing: name) }
        let after = try store.history(name)
        #expect(history.count == vector.retained)
        #expect(after.map(\.number) == history.map(\.number))
        #expect(after.map(\.markdown) == history.map(\.markdown))
        #expect(try String(contentsOf: file, encoding: .utf8) == current)
    }

    @Test func immutableOldestArchiveRefusesSaveWithoutChangingTheRecipe() throws {
        struct Vector: Decodable { let own: String; let retained: Int; let failedSaveSuffix: String }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillEditorStore(shared: root.appending(path: "shared"), data: root)
        let name = try store.save(vector.own, creating: true)
        for revision in 1...vector.retained { try store.save(vector.own + "Beat \(revision).\n", editing: name) }
        let folder = root.appending(path: "skills/\(name)")
        let versions = folder.appending(path: "versions")
        let oldest = versions.appending(path: "1.md")
        let current = try String(contentsOf: folder.appending(path: "SKILL.md"), encoding: .utf8)
        let history = try store.history(name)
        let proposed = vector.own + vector.failedSaveSuffix
        do {
            try #require(chflags(oldest.path, UInt32(UF_IMMUTABLE)) == 0)
            defer { _ = chflags(oldest.path, 0) }
            #expect(throws: SkillEditorStore.EditError.self) { try store.save(proposed, editing: name) }
            let after = try store.history(name)
            #expect(after.map(\.number) == history.map(\.number))
            #expect(after.map(\.markdown) == history.map(\.markdown))
            #expect(after.map(\.modified) == history.map(\.modified))
            #expect(try String(contentsOf: folder.appending(path: "SKILL.md"), encoding: .utf8) == current)
        }
        #expect(try store.history(name).count == vector.retained)
        try store.save(proposed, editing: name)
    }

    @Test func editsLibraryWithoutTouchingShippedSkills() throws {
        struct Vector: Decodable {
            struct Collision: Decodable { let folder: String; let header: String; let error: String }
            let collision: Collision
            let shipped: String
            let own: String
            let preferences: [String: SkillLibrary.Preference]
            let saves: Int
            let retained: Int
            let fallback: String
            let invalid: String
        }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = root.appending(path: "shared")
        let data = root.appending(path: "data")
        let file = shared.appending(path: "skills/sample-recipe/SKILL.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try vector.shipped.write(to: file, atomically: true, encoding: .utf8)
        let store = SkillEditorStore(shared: shared, data: data)

        #expect(throws: SkillEditorStore.EditError.self) { try store.save(vector.invalid) }
        let collisionFile = data.appending(path: "skills/\(vector.collision.folder)/SKILL.md")
        let collisionText = vector.own.replacingOccurrences(of: "name: \(vector.collision.folder)", with: "name: \(vector.collision.header)")
        try FileManager.default.createDirectory(at: collisionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try collisionText.write(to: collisionFile, atomically: true, encoding: .utf8)
        #expect {
            try store.save(vector.own, creating: true)
        } throws: { $0.localizedDescription == vector.collision.error }
        #expect {
            try store.save(vector.own, editing: vector.collision.header)
        } throws: { $0.localizedDescription == vector.collision.error }
        #expect(try String(contentsOf: collisionFile, encoding: .utf8) == collisionText)
        try store.save(vector.own, editing: vector.collision.folder)
        #expect(try store.history(vector.collision.folder).first?.markdown == collisionText)
        try store.save(vector.own)
        for revision in 1...vector.saves { try store.save(vector.shipped + "Beat \(revision).\n") }
        let versions = try store.history("sample-recipe")
        #expect(versions.map(\.number) == Array((vector.saves - vector.retained + 1)...vector.saves).reversed())
        let previous = try #require(versions.last)
        try store.restore("sample-recipe", version: previous.number)
        #expect(try store.history("sample-recipe").first?.number == vector.saves + 1)
        #expect(store.library().entries.first { $0.name == "sample-recipe" }?.markdown == previous.markdown)

        try store.setPreference("sample-recipe", .init(enabled: true, starred: true))
        #expect(store.library().matching("").first?.name == "sample-recipe")
        for (name, value) in vector.preferences { try store.setPreference(name, value) }
        let payload = try Data(contentsOf: data.appending(path: "skills/preferences.json"))
        #expect(try JSONDecoder().decode([String: SkillLibrary.Preference].self, from: payload) == vector.preferences)
        let disabled = store.library()
        #expect(disabled.matching("").map(\.name) == ["a-draft"])
        #expect(disabled.binding(for: .claudeMode)?.notice == vector.fallback)
        #expect(disabled.binding(for: .claudeMode)?.skill.text == "Shipped beats.")
        try store.reset("sample-recipe")
        #expect(try store.history("sample-recipe").count == vector.retained)
        #expect(store.library().entries.first { $0.name == "sample-recipe" }?.isOverride == false)
        #expect(try String(contentsOf: file, encoding: .utf8) == vector.shipped)
        let lastVersion = try #require(store.history("sample-recipe").first?.number)
        try store.save(vector.shipped, editing: "sample-recipe")
        try store.reset("sample-recipe")
        let resetVersion = try #require(store.history("sample-recipe").first)
        #expect(resetVersion.number == lastVersion + 1)
        #expect(resetVersion.markdown == vector.shipped)
    }

    @Test func refusesWritesThroughAnAliasAboveTheDataDirectory() throws {
        struct Vector: Decodable { let aliasedData: String; let own: String }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appending(path: "real")
        let alias = root.appending(path: "alias")
        try FileManager.default.createDirectory(at: real.appending(path: vector.aliasedData), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let store = SkillEditorStore(shared: real.appending(path: "shared"), data: alias.appending(path: vector.aliasedData))
        #expect(throws: SkillEditorStore.EditError.self) { try store.save(vector.own, creating: true) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.appending(path: vector.aliasedData).path).isEmpty)
    }

    @Test func refusesWritesWhenTheShippedSkillsLinkResolvesToTheFilesystemRoot() throws {
        struct Vector: Decodable { let own: String }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let shared = root.appending(path: "shared")
        let data = root.appending(path: "data")
        try files.createDirectory(at: shared, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: shared.appending(path: "skills"), withDestinationURL: URL(fileURLWithPath: "/", isDirectory: true))
        let store = SkillEditorStore(shared: shared, data: data)
        #expect(throws: SkillEditorStore.EditError.self) { try store.save(vector.own, creating: true) }
        #expect(!files.fileExists(atPath: data.appending(path: "skills").path))
    }

    @Test func replacesTheShippedBindingAndFallsBackForAnUnavailableOverride() throws {
        struct Vector: Decodable {
            let shipped: String
            let unboundOverride: String
            let invalidOverride: String
            let movedAction: String
            let fallback: String
            let invalidFallback: String
        }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let movedRun = try #require(SkillLibrary.Run(rawValue: vector.movedAction))
        let shipped = ["sample-recipe": vector.shipped]
        let override = ["sample-recipe": vector.unboundOverride]
        #expect(SkillLibrary(shipped: shipped, creator: override).binding(for: .claudeMode) == nil)
        let disabled = SkillLibrary(shipped: shipped, creator: override, preferences: ["sample-recipe": .init(enabled: false)])
        #expect(disabled.binding(for: .claudeMode)?.notice == vector.fallback)
        #expect(disabled.binding(for: .claudeMode)?.skill.text == "Shipped beats.")
        let invalid = SkillLibrary(shipped: shipped, creator: ["sample-recipe": vector.invalidOverride])
        #expect(invalid.binding(for: .claudeMode)?.notice == vector.invalidFallback)
        #expect(invalid.binding(for: .claudeMode)?.skill.text == "Shipped beats.")

        func moved(_ text: String) -> [String: String] {
            ["sample-recipe": text.replacingOccurrences(of: "category: Clips\n", with: "category: Clips\nruns: \(vector.movedAction)\n")]
        }
        let movedEnabled = SkillLibrary(shipped: shipped, creator: moved(vector.unboundOverride))
        #expect(movedEnabled.binding(for: .claudeMode) == nil)
        #expect(movedEnabled.binding(for: movedRun)?.skill.text == "Use the alternate beat.")
        let movedDisabled = SkillLibrary(shipped: shipped, creator: moved(vector.unboundOverride), preferences: ["sample-recipe": .init(enabled: false)])
        let movedInvalid = SkillLibrary(shipped: shipped, creator: moved(vector.invalidOverride))
        for (library, notice) in [(movedDisabled, vector.fallback), (movedInvalid, vector.invalidFallback)] {
            #expect(library.binding(for: .claudeMode)?.notice == notice)
            #expect(library.binding(for: .claudeMode)?.skill.text == "Shipped beats.")
            #expect(library.binding(for: movedRun) == nil)
        }
    }

    @Test func unavailableDuplicateDoesNotHideTheShippedBinding() throws {
        struct Vector: Decodable {
            struct Duplicate: Decodable { let name: String; let valid: String; let invalid: String }
            let shipped: String
            let unboundOverride: String
            let duplicateBinding: Duplicate
            let fallback: String
        }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let duplicate = vector.duplicateBinding
        let shipped = ["sample-recipe": vector.shipped]
        let creator = ["sample-recipe": vector.unboundOverride, duplicate.name: duplicate.valid]
        let shippedOff = ["sample-recipe": SkillLibrary.Preference(enabled: false)]
        let enabled = SkillLibrary(shipped: shipped, creator: creator, preferences: shippedOff)
        #expect(enabled.binding(for: .claudeMode)?.skill.name == duplicate.name)
        let off = SkillLibrary(shipped: shipped, creator: creator, preferences: shippedOff.merging([duplicate.name: .init(enabled: false)]) { first, _ in first })
        let invalid = SkillLibrary(shipped: shipped, creator: ["sample-recipe": vector.unboundOverride, duplicate.name: duplicate.invalid], preferences: shippedOff)
        for library in [off, invalid] {
            let fallback = library.binding(for: .claudeMode)
            #expect(fallback?.skill.name == "sample-recipe")
            #expect(fallback?.notice == vector.fallback)
        }
    }

    @Test func showsWhenTheArchivedTextWasSaved() throws {
        struct Vector: Decodable { let own: String; let savedAtUnixSeconds: TimeInterval }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/editor.json")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillEditorStore(shared: root.appending(path: "shared"), data: root.appending(path: "data"))
        let name = try store.save(vector.own, creating: true)
        let file = root.appending(path: "data/skills/\(name)/SKILL.md")
        let saved = Date(timeIntervalSince1970: vector.savedAtUnixSeconds)
        try FileManager.default.setAttributes([.modificationDate: saved], ofItemAtPath: file.path)
        try store.save(vector.own + "A subsequent edit.", editing: name)
        #expect(try store.history(name).first?.modified == saved)
    }

    @Test func resolvesTheEffectiveLibrary() throws {
        struct Vector: Decodable {
            let shipped: [String: String]
            let creator: [String: String]
            let expected: [Expected]
        }
        struct Expected: Decodable {
            let name: String
            let category: String
            let description: String?
            let runs: String?
            let text: String?
            let reason: String?
        }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/library.json")
        let library = SkillLibrary(shipped: vector.shipped, creator: vector.creator)
        #expect(library.entries.map(\.name) == vector.expected.map(\.name))
        for expected in vector.expected {
            let entry = try #require(library.entries.first { $0.name == expected.name })
            #expect(entry.category.rawValue == expected.category)
            if let description = expected.description { #expect(entry.description == description) }
            #expect(entry.runs == expected.runs)
            #expect(entry.resolved?.text == expected.text)
            #expect(entry.reason == expected.reason)
        }
    }
}
