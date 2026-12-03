import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct AgentChatLinkTests {
    @Test(arguments: [false, true]) func pointToRoundTripsTheFullLinkAndOmitsEmptyLinks(hasLink: Bool) async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let target = String(repeating: "x", count: 200)
        let call: JSONValue = .object(["tool": .string("point_to"), "args": .object([
            "panel": .string("settingsAI"), "target": .string(target)
        ])])
        let reply: JSONValue = .object(["say": .string("Ready"), "done": .bool(true), "calls": .array(hasLink ? [call] : [])])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: [reply]), model: "fixture")
        await session.send(.init(text: "Where are AI settings?"))
        let stored = try ProjectJSON.encode(session.project)
        let reloaded = try ProjectJSON.decode(stored)
        let roundTrip = try ProjectJSON.encode(reloaded)
        #expect(roundTrip == stored)
        let wire = try JSONDecoder().decode(JSONValue.self, from: roundTrip)
        let turn = try #require(wire[ai: "agentThread"][ai: "turns"].aiArray.last)
        #expect(turn.aiObject?["links"] == (hasLink ? .array([
            .object(["panel": .string("settingsAI"), "label": .string("Open AI Settings"), "target": .string(target)])
        ]) : nil))
    }
}
