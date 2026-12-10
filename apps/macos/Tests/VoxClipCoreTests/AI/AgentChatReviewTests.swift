import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct AgentChatReviewTests {
    private struct Replay: Decodable {
        let project: JSONValue
        let request: String
        let reason: String
        let replies: [JSONValue]
    }

    @Test func aFlagDoesNotClaimTheSafeEditBesideIt() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/review-decisions.json")
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.replies), model: "fixture")

        await session.send(.init(text: replay.request))

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turn = try #require(saved.agentThread?.turns.last)
        try #require(turn.steps.first?.ok == true, "\(turn.steps.map(\.digest))")
        #expect(turn.changes.map { turn.reviewState(for: $0) } == [.applied, .needsYou])
        #expect(turn.changes.map(\.check) == [nil, replay.reason])
        #expect(turn.changes.map(\.reviewVersion) == [1, 1])
        #expect(saved.edits.clips.first?.title == "The paper desk")
        #expect(saved.edits.cutWordIds.contains("w3"))
    }
}
