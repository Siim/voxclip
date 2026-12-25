import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// The chat looks at the finished picture (scene plan, package 2): the frames go to the next request as labelled images,
/// and looking writes nothing, adds no change or undo step and buys nothing.
@Suite(.offlineFixtures) struct AgentChatFinishedFramesTests {
    private func reply(_ say: String, done: Bool = true, calls: [JSONValue] = []) -> JSONValue {
        .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
    }

    @Test @MainActor func theChatSeesLabelledFinishedFramesAndLookingChangesNothing() async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/five-questions.voxclip"))
        let look: JSONValue = .object(["tool": .string("read_frames"), "args": .object([
            "times": .array([.number(8), .number(9)]), "picture": .string("finished"), "clipId": .string("fq-clip-1")])])
        let connector = ScriptedConnector(replies: [reply("Looking at the clip.", done: false, calls: [look]), reply("It looks right.")])
        await connector.setImageSupport(true)
        let drawn = Mutex<[[Double]]>([])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
            finishedFrames: { _, _, times in
                drawn.withLock { $0.append(times) }
                return times.map { .init(renderedSeconds: $0, jpeg: Data([255, 216, 255, 217]).base64EncodedString()) }
            })
        var saved = 0
        session.saveProposal = { _ in saved += 1; return nil }
        await session.send(.init(text: "Does the clip look right?"))
        let requests = await connector.requests
        try #require(requests.count == 2, "Chat stopped at \(session.status)")
        #expect(drawn.withLock { $0.count } == 1)
        let labels = requests[1].images.map(\.label)
        let times = try #require(drawn.withLock { $0.first })
        #expect(labels == times.map { "Finished frame of the clip at \(HarnessFinishedPicture.seconds($0)) seconds" })
        #expect(requests[1].images.allSatisfy { $0.data == Data([255, 216, 255, 217]) })
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.changes.isEmpty)
        #expect(turn.offers.isEmpty)
        #expect(saved == 0)
        #expect(session.project.edits == project.edits)
        #expect(session.project.clipEffects == project.clipEffects)
        #expect(session.project.clipControls == project.clipControls)
        #expect(session.project.music == project.music)
    }
}
