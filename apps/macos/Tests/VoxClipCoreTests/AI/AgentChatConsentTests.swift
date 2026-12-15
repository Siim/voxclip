import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct AgentChatConsentTests {
    @Test func stopDuringPreflightHoldsTheStoppedRequestBehindRunOn() async throws {
        let (entered, signalEntered) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [], availability: {
            signalEntered.yield(())
            for await _ in released { break }
            return .ready
        })
        let done: JSONValue = .object(["say": .string("Ready"), "done": .bool(true), "calls": .array([])])
        await connector.append(done)
        await connector.append(done)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let sending = Task { await session.send(.init(text: "Stopped request")) }
        for await _ in entered { break }
        session.stop()
        release.finish()
        await sending.value
        await session.waitUntilIdle()
        #expect(session.status == .stopped)
        #expect(await connector.requests.isEmpty)
        // Stop holds the queue and never loses input (#112): the request waits, saved, behind Run on.
        #expect(session.needsResume && session.queuedRequests.map(\.request.text) == ["Stopped request"])
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 1)
        #expect(session.project.agentThread?.turns.map(\.request.text) == ["Stopped request"])
    }

    @Test(arguments: [ConnectorID.openai, .anthropic, .claudeCode])
    func keySendsAskOnceWithoutStartingTheFirstRequest(_ id: ConnectorID) async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let done: JSONValue = .object(["say": .string("Ready"), "done": .bool(true), "calls": .array([])])
        let connector = ScriptedConnector(id: id, authMethod: "api_key", replies: [done, done])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "fixture", estimatedUSD: 0.02...0.06)
        await session.send(.init(text: "Look at this clip"))

        guard case .approvalRequired(let approval) = session.status else { Issue.record("Expected inline approval"); return }
        #expect(approval.action == .agentChat)
        #expect(approval.connector == id)
        #expect(approval.estimatedUSD == 0.02...0.06)
        #expect(await connector.requests.isEmpty)
        // The waiting request is saved as queued (nothing sent) so closing the chat keeps it for Resume.
        #expect(session.project.agentThread?.turns.map(\.state) == [.queued])
        #expect(session.project.agentThread?.turns.map(\.request.text) == ["Look at this clip"])

        await session.respond(to: approval, allow: true)
        await session.send(.init(text: "Look again"))
        let requests = await connector.requests
        #expect(requests.map(\.feature) == [.agentChat, .agentChat])
        let arguments = requests.first?.schema[ai: "properties"][ai: "calls"][ai: "items"][ai: "properties"][ai: "args"]
        #expect(arguments?[ai: "additionalProperties"] == .bool(false))
        #expect(arguments?[ai: "required"] == .array([.string("json")]))
        #expect(session.project.agentThread?.turns.count == 2)
    }
}
