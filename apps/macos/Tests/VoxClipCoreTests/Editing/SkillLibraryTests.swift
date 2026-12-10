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
            let action: String
            let preferred: String?
            let text: String?
            let fallback: Bool
            let invalid: String?
        }
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/skills/bindings.json")
        #expect(Set(SkillLibrary.Run.allCases.map(\.rawValue)) == Set(vector.runs))
        for example in vector.cases {
            let library = SkillLibrary(shipped: vector.shipped, creator: example.creator)
            let binding = SkillLibrary.Run(rawValue: example.action).flatMap {
                library.binding(for: $0, preferred: example.preferred)
            }
            #expect(binding?.skill.text == example.text)
            #expect((binding?.notice != nil) == example.fallback)
            if let invalid = example.invalid {
                let entry = try #require(library.entries.first { $0.name == invalid })
                #expect(entry.reason != nil)
            }
        }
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
