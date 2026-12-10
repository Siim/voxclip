import Foundation
import Testing
import VoxClipCore
import VoxClipTestSupport

@Suite(.offlineFixtures) struct SkillLibraryTests {
    @Test func editsLibraryWithoutTouchingShippedSkills() throws {
        struct Vector: Decodable {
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
        #expect(disabled.boundSkill("sample-action")?.notice == vector.fallback)
        #expect(disabled.boundSkill("sample-action")?.skill.text == "Shipped beats.")
        try store.reset("sample-recipe")
        #expect(try store.history("sample-recipe").count == vector.retained)
        #expect(store.library().entries.first { $0.name == "sample-recipe" }?.isOverride == false)
        #expect(try String(contentsOf: file, encoding: .utf8) == vector.shipped)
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
