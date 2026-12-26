import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// A change inside an effect counts as that effect when the chat's summary is checked (review 2 of the finished picture,
/// finding J): its kind is looked up by its id in the project, and an effect whose kind can't be found matches any effect
/// word, so a truthful summary never costs a second request. The cases in
/// shared/fixtures/agent-chat/summary-effect-cases.json, which Windows runs too.
@Suite(.offlineFixtures) struct AgentChatSummaryEffectCasesTests {
    struct Cases: Decodable {
        struct Patch: Decodable { let path: String; let before: JSONValue; let after: JSONValue }
        struct Case: Decodable { let name: String; let patches: [Patch]; let summary: String; let missing: String? }
        let project: String
        let effects: [ClipEffect]
        let cases: [Case]
    }

    static let cases = try! FixtureLoader.decode(Cases.self, at: "fixtures/agent-chat/summary-effect-cases.json")

    @Test(arguments: cases.cases.map(\.name))
    func aChangeInsideAnEffectCountsAsThatEffect(_ name: String) throws {
        let test = try #require(Self.cases.cases.first { $0.name == name })
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/\(Self.cases.project)"))
        project.clipEffects = Self.cases.effects
        let change = AgentChange(id: "t1-c1", label: "The change", undoName: "Agent edit",
                                 patch: test.patches.map { AgentPatch(path: $0.path, before: $0.before, after: $0.after) })
        #expect(AgentChatMatch.missing(in: test.summary, changes: [change], revised: [], projects: [project]) == test.missing)
    }
}
