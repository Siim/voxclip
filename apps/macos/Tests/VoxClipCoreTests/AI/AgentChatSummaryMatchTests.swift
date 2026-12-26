import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// The final summary is checked against the changes the turn made (AgentChatMatch). A title that propose_timeline added is a
/// title change, so "Added two titles" ends the turn; a summary that names a title nobody added still gets one retry.
@Suite(.offlineFixtures) @MainActor struct AgentChatSummaryMatchTests {
    typealias IDs = AgentChatProposalIDsTests

    static func turn(_ steps: [JSONValue]) async throws -> (AgentChatSession, [String]) {
        let connector = ScriptedConnector(replies: steps)
        let session = try AgentChatSession(project: try IDs.project(), shared: SharedResources.locate(), connector: connector, model: "fixture")
        session.context = .init(clipID: IDs.clip)
        await session.send(.init(text: "Put the words on screen."))
        return (session, await connector.requests.map(\.instruction))
    }

    @Test func addedTitlesMatchTheTitlesTheProposalAdded() async throws {
        let (session, requests) = try await Self.turn([
            IDs.step("Adding the titles.", [IDs.propose([IDs.effect("motionTitle", 9, 11, text: "The main point"),
                                                         IDs.effect("motionTitle", 13, 16, text: "What comes next")])]),
            IDs.step("Added two titles.", [], done: true),
        ])
        #expect(requests.count == 2, "stopped at \(session.status)")
        #expect(!requests.joined().contains("Your summary mentions"))
        #expect(session.project.agentThread?.turns.last?.summary == "Added two titles.")
    }

    @Test func aTitleTheTurnDidntAddStillGetsTheRetry() async throws {
        let (_, requests) = try await Self.turn([
            IDs.step("Adding the name.", [IDs.propose([IDs.effect("lowerThird", 13, 16, text: "Ada Example")])]),
            IDs.step("Added a title.", [], done: true),
            IDs.step("Added a lower third with the name.", [], done: true),
        ])
        try #require(requests.count == 3)
        #expect(requests[2].contains("Your summary mentions title, but no title change was made."))
    }
}
