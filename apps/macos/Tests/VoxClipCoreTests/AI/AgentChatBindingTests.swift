import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// The connector is pinned for a busy period (#112): the session reads the app's provider only at the idle → busy edge,
/// and keeps its binding until it is idle again. Windows runs the same cases.
@Suite(.offlineFixtures) @MainActor struct AgentChatBindingTests {
    private struct Clips: Decodable { let project: String; let clip1: String; let clip2: String }
    private static let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])

    private actor Gate {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
        func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    /// The app's provider: the test changes what it says, as a Settings change would.
    private final class Choice { var current: AgentChatProvision; init(_ current: AgentChatProvision) { self.current = current } }

    private func session(_ choice: Choice) throws -> (AgentChatSession, Clips) {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), provider: { choice.current })
        return (session, clips)
    }

    private func bound(_ connector: ScriptedConnector, _ model: String) -> AgentChatProvision {
        .bound(AgentChatBinding(connectorID: connector.id, model: model), connector)
    }

    private func key(_ connector: ScriptedConnector, _ model: String) -> String {
        AgentChatBinding(connectorID: connector.id, model: model).key
    }

    @Test func everyStartInABusyPeriodRunsOnTheBindingItBeganWith() async throws {
        let gate = Gate()
        let done = Self.done
        let a = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let b = ScriptedConnector(id: .codex, replies: [done])
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        let deadline = ContinuousClock.now + .seconds(10)
        while await a.requests.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(session.isBusy && session.binding?.model == "model-a")

        // The provider changes mid-busy: a follower on the same clip and a request on another clip stay on A.
        choice.current = bound(b, "model-b")
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        #expect(await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) == nil)
        #expect(session.binding?.model == "model-a")
        await gate.open()
        await first.value
        await session.waitUntilIdle()
        #expect(await a.requests.count == 3)
        #expect(await b.requests.isEmpty)
        #expect(!session.isBusy && session.binding == nil)

        // The first request after idle reads the provider again.
        #expect(await session.send(.init(text: "Tighten clip two again", aim: .clip(clips.clip2))) == nil)
        await session.waitUntilIdle()
        #expect(await b.requests.count == 1)
        #expect(await a.requests.count == 3)
    }

    @Test func anIdleStartTheProviderRefusesReturnsItsReasonAndKeepsNothing() async throws {
        let choice = Choice(.refused("Choose an agent in Settings."))
        let (session, clips) = try session(choice)
        #expect(await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) == "Choose an agent in Settings.")
        #expect(session.queuedRequests.isEmpty && !session.isBusy)
        #expect(session.project.agentThread?.turns.isEmpty ?? true)
    }

    @Test func keyApprovalBelongsToTheBindingNotTheThread() async throws {
        let a = ScriptedConnector(authMethod: "api_key", replies: [Self.done])
        let b = ScriptedConnector(id: .codex, authMethod: "api_key", replies: [Self.done])
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        let approval = try #require(session.approvalBanner)
        #expect(await session.respond(to: approval, allow: true) == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 1)

        // Idle, the agent changes. B was never allowed: its banner shows and nothing reaches it.
        choice.current = bound(b, "model-b")
        await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2)))
        #expect(session.approvalBanner != nil)
        #expect(await b.requests.isEmpty)
    }

    @Test func notNowThenAnotherAgentRunsTheQueueOnlyAfterItsOwnCheck() async throws {
        let a = ScriptedConnector(authMethod: "api_key", replies: [Self.done])
        let b = ScriptedConnector(id: .codex, authMethod: "api_key", replies: [Self.done])
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        let approval = try #require(session.approvalBanner)
        await session.respond(to: approval, allow: false)
        // Not now ends the hold: the request stays saved for Run on, nothing is busy and nothing is pinned.
        #expect(session.approvalBanner == nil && session.neededApproval == nil)
        #expect(session.needsResume && !session.isBusy && session.binding == nil)

        choice.current = bound(b, "model-b")
        // Run on carries the binding its header named: the old one is refused, and B's own check asks again.
        #expect(session.resumeQueued(binding: key(a, "model-a")) == AgentChatSession.agentChangedReason)
        #expect(session.needsResume)
        #expect(session.resumeQueued(binding: key(b, "model-b")) == nil)
        await session.waitUntilIdle()
        #expect(session.approvalBanner != nil)
        #expect(await a.requests.isEmpty)
        #expect(await b.requests.isEmpty)
    }

    @Test func anAllowForAnAgentThatChangedIsRefusedAndTheQueueWaitsForTheNewOne() async throws {
        let a = ScriptedConnector(authMethod: "api_key", replies: [Self.done])
        let b = ScriptedConnector(id: .codex, replies: [Self.done])
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        let approval = try #require(session.approvalBanner)

        choice.current = bound(b, "model-b")
        #expect(await session.respond(to: approval, allow: true) == AgentChatSession.agentChangedReason)
        #expect(session.approvalBanner == nil && session.needsResume)
        #expect(session.resumeQueued(binding: key(b, "model-b")) == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.isEmpty)
        #expect(await b.requests.count == 1)
    }

    @Test func anAnswerInABusyPeriodGoesToTheAgentThatAsked() async throws {
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let a = ScriptedConnector(replies: [asking, Self.done])
        let b = ScriptedConnector(id: .codex, replies: [Self.done])
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        let question = try #require(session.openQuestions.first)
        #expect(session.isBusy && session.binding?.model == "model-a")

        // The provider changes while the question is open: the answer still goes to the agent that asked.
        choice.current = bound(b, "model-b")
        #expect(await session.answer(turnID: question.turnID, answer: .init(text: "Crisp", aim: .clip(clips.clip1))) == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 2)
        #expect(await b.requests.isEmpty)
        // An answer to a question that closed is refused at once, and nothing is sent.
        #expect(await session.answer(turnID: question.turnID, answer: .init(text: "Warm")) == AgentChatSession.questionClosedReason)
        #expect(await a.requests.count == 2)
    }

    @Test func aResumeOnAnotherAgentRunsThereAndSaysSoOnItsRow() async throws {
        let a = ScriptedConnector(script: [{ _, _ in throw LLMError.modelNotFound("model-a") }])
        let b = ScriptedConnector(id: .codex, replies: [Self.done])
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        #expect(session.project.agentThread?.turns.first?.connector == ConnectorID.claudeCode.rawValue)

        // Idle, the agent changes, and the creator resumes: the turn runs on B and its row names B before it goes out.
        choice.current = bound(b, "model-b")
        await session.resume()
        await session.waitUntilIdle()
        #expect(await b.requests.count == 1)
        let row = try #require(session.project.agentThread?.turns.first)
        #expect(row.connector == ConnectorID.codex.rawValue && row.model == "model-b")
        #expect(row.state == .kept)
    }

    /// The editor's review level and live context, as the app's readers give them now.
    private final class Live { var level = AgentReviewLevel.balanced; var cap: Decimal = 1 }

    @Test func runOnAfterReopenReadsTheLiveReviewLevelAndContext() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        // A request saved in the queue, as after reopening the project.
        let saved = AgentTurn(id: "saved", createdAt: Date(timeIntervalSince1970: 0),
                              request: .init(text: "Tighten clip one", aim: .clip(clips.clip1)), connector: "claude-code",
                              model: "model-a", state: .queued)
        project.agentThread = AgentThread(id: "reopened", turns: [saved])
        let a = ScriptedConnector(replies: [Self.done])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), provider: { [a] in
            .bound(AgentChatBinding(connectorID: a.id, model: "model-a"), a)
        })
        let live = Live()
        session.readReviewLevel = { live.level }
        session.readContext = { .init(clipID: clips.clip1, capLeft: live.cap) }
        // The creator changes both after the session was made: Run on reads them as they are then.
        live.level = .more
        live.cap = Decimal(string: "7.31")!
        #expect(session.needsResume)
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        let sent = try #require(await a.requests.first)
        #expect((sent.system + sent.instruction).contains("Check with me — More:"))
        #expect(sent.instruction.contains("7.31"))
    }
}
