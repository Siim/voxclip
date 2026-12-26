import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// A second picture never removes the first (review 2 of the finished picture, finding C). Planned footage ids count from 0
/// in every proposal, so new footage takes an id no placement in the project has: the cases in
/// shared/fixtures/agent-chat/footage-ids-cases.json, which Windows runs too.
@Suite(.offlineFixtures) @MainActor struct AgentChatFootageIDsTests {
    struct Cases: Decodable {
        struct Placed: Decodable { let id: String; let footageStart: Double }
        struct Case: Decodable { let name: String; let saved: [[JSONValue]]; let proposals: [[JSONValue]]; let footage: [Placed] }
        let project: String
        let clipId: String
        let companionFrom: String
        let cases: [Case]
    }
    struct Mark: Decodable {
        struct Placed: Decodable { let recordingHash: String; let companion: MediaReference }
        let placed: Placed
    }

    nonisolated static let cases = try! FixtureLoader.decode(Cases.self, at: "fixtures/agent-chat/footage-ids-cases.json")

    /// `effects` with the companion recording's key in their footage.
    static func propose(_ effects: [JSONValue], clip: String, key: String) -> JSONValue {
        let keyed = effects.map { effect -> JSONValue in
            guard case .object(var fields) = effect, case .object(var footage)? = fields["footage"] else { return effect }
            footage["sourceKey"] = .string(key)
            fields["footage"] = .object(footage)
            return .object(fields)
        }
        return .object(["tool": .string("propose_timeline"),
                        "args": .object(["clipId": .string(clip), "reason": .string("On screen."), "effects": .array(keyed)])])
    }

    /// One turn of `proposals` on `project`, then an answer; every proposal must apply.
    static func run(_ project: Project, _ proposals: [[JSONValue]], clip: String, key: String) async throws -> Project {
        let replies: [JSONValue] = proposals.map { effects in
            .object(["say": .string("Placing it."), "calls": .array([propose(effects, clip: clip, key: key)]), "done": .bool(false)])
        } + [.object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])]
        let connector = ScriptedConnector(replies: replies)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        session.context = .init(clipID: clip)
        await session.send(.init(text: "Show the overhead view."))
        let steps = (session.project.agentThread?.turns.last?.steps ?? []).map { "\($0.tool) \($0.ok): \($0.digest.prefix(300))" }
        try #require(await connector.requests.count == proposals.count + 1, "stopped at \(session.status) after \(steps)")
        try #require(session.project.agentThread?.turns.last?.steps.allSatisfy(\.ok) == true, "\(steps)")
        return session.project
    }

    @Test(arguments: cases.cases.map(\.name))
    func newFootageNeverTakesAPlacementsID(_ name: String) async throws {
        let cases = Self.cases, test = try #require(cases.cases.first { $0.name == name })
        let mark = try FixtureLoader.decode(Mark.self, at: "fixtures/\(cases.companionFrom)")
        var project = try ContextDemoProject.upgradeToV4(ProjectJSON.decode(FixtureLoader.data("fixtures/\(cases.project)")))
        project.media.source.recordingHash = mark.placed.recordingHash
        project.media.additionalSources = [mark.placed.companion]
        let key = mark.placed.companion.footageKey
        if !test.saved.isEmpty {
            project = try await Self.run(project, test.saved, clip: cases.clipId, key: key)
            project.agentThread = nil
        }
        project = try await Self.run(project, test.proposals, clip: cases.clipId, key: key)
        let placed = project.media.footage.filter { $0.clipID == cases.clipId }.sorted { $0.start < $1.start }
        #expect(placed.map(\.id) == test.footage.map(\.id))
        #expect(placed.map(\.footage.start) == test.footage.map(\.footageStart))
    }
}
