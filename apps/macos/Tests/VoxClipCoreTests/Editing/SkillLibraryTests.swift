import Testing
import VoxClipCore
import VoxClipTestSupport

@Suite(.offlineFixtures) struct SkillLibraryTests {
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
