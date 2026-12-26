import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// A revision of a whole waiting turn takes its old title away (review 2 of the finished picture, finding D): without an
/// aimed change the turn's inverse is the basis, in the preview and when it is applied, as on Windows. Keep leaves only the
/// new title and Undo brings back the state before the turn: the cases in
/// shared/fixtures/agent-chat/whole-turn-revision-cases.json, which Windows runs too.
@Suite(.offlineFixtures) @MainActor struct AgentChatWholeTurnRevisionTests {
    struct Cases: Decodable {
        struct Case: Decodable {
            let name: String
            let first: [JSONValue]
            let revision: [JSONValue]
            let proposed: [String]
            let kept: [String]
            let undone: [String]
        }
        let project: String
        let clipId: String
        let cases: [Case]
    }

    nonisolated static let cases = try! FixtureLoader.decode(Cases.self, at: "fixtures/agent-chat/whole-turn-revision-cases.json")

    static func reply(_ effects: [JSONValue], clip: String, revises: String? = nil) -> JSONValue {
        var args: [String: JSONValue] = ["clipId": .string(clip), "reason": .string("On screen."), "effects": .array(effects)]
        args["revises"] = revises.map(JSONValue.string)
        return .object(["say": .string("Placing it."), "done": .bool(false),
                        "calls": .array([.object(["tool": .string("propose_timeline"), "args": .object(args)])])])
    }

    static let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])

    static func titles(_ project: Project, clip: String) -> [String] {
        project.clipEffects.filter { $0.clipId == clip && $0.kind == .title }.sorted { $0.start < $1.start }.compactMap(\.text)
    }

    static func send(_ project: Project, _ replies: [JSONValue], clip: String, text: String) async throws -> Project {
        let connector = ScriptedConnector(replies: replies)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        session.context = .init(clipID: clip)
        await session.send(.init(text: text))
        let steps = (session.project.agentThread?.turns.last?.steps ?? []).map { "\($0.tool) \($0.ok): \($0.digest.prefix(300))" }
        try #require(await connector.requests.count == replies.count, "stopped at \(session.status) after \(steps)")
        try #require(session.project.agentThread?.turns.last?.steps.allSatisfy(\.ok) == true, "\(steps)")
        return session.project
    }

    @Test(arguments: cases.cases.map(\.name))
    func aWholeTurnRevisionTakesTheOldTitleAway(_ name: String) async throws {
        let cases = Self.cases, test = try #require(cases.cases.first { $0.name == name })
        let clip = cases.clipId
        let start = try ProjectJSON.decode(FixtureLoader.data("fixtures/\(cases.project)"))
        let first = try await Self.send(start, [Self.reply(test.first, clip: clip), Self.done], clip: clip, text: "Put a title on.")
        let turn = try #require(first.agentThread?.turns.last)
        try #require(turn.isPending)
        let revised = try await Self.send(first, [Self.reply(test.revision, clip: clip, revises: turn.id), Self.done], clip: clip,
                                          text: "Make the title say Final.")
        #expect(Self.titles(revised, clip: clip) == test.proposed)
        #expect(Self.titles(try AgentTurns.keep(revised, turnId: turn.id), clip: clip) == test.kept)
        let undone = try AgentTurns.undo(revised, plan: AgentTurns.planUndo(revised, turnId: turn.id))
        #expect(Self.titles(undone, clip: clip) == test.undone)
        #expect(undone.clipEffects == start.clipEffects)
    }
}
