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

    @Test func makingASessionNeverReadsTheProvider() async throws {
        final class Reads { var count = 0 }
        let reads = Reads()
        let a = ScriptedConnector(replies: [Self.done])
        let choice = Choice(bound(a, "model-a"))
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
                                           provider: { reads.count += 1; return choice.current })
        // The chat opening reads nothing (#112): the first send's idle → busy edge is the one read.
        #expect(reads.count == 0)
        #expect(await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) == nil)
        await session.waitUntilIdle()
        #expect(reads.count == 1)
        #expect(await a.requests.count == 1)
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

    private nonisolated static func message(_ instruction: String) -> String {
        let marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n"
        guard let range = instruction.range(of: marker) else { return instruction }
        return String(instruction[range.upperBound...].prefix { $0 != "\n" })
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(await condition(), "The session never reached the state the test waits for")
    }

    @Test(.timeLimit(.minutes(5))) func aPromotedFollowerKeepsThePinAndASendDuringItStaysOnA() async throws {
        let first = Gate(), follower = Gate()
        let done = Self.done
        let a = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                let message = Self.message(request.instruction)
                if message.contains("Tighten clip one") { await first.wait() }
                if message.contains("Then trim clip one") { await follower.wait() }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let b = ScriptedConnector(id: .codex, replies: [done, done, done])
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await until { await a.requests.count == 1 }
        let queued = Task { await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) }
        try await until { session.scheduler.queued.count == 1 }

        // Settings changes, then the first request ends and its follower is promoted (#112): the busy period never ends.
        choice.current = bound(b, "model-b")
        await first.open()
        try await until { await a.requests.count == 2 }
        #expect(session.isBusy && session.binding?.model == "model-a")
        #expect(await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) == nil)
        #expect(session.binding?.model == "model-a")
        await follower.open()
        _ = await (running.value, queued.value)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 3)
        #expect(await b.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(5))) func allowAfterAStopReleasesOnlyTheApprovalAndRunOnRunsTheQueue() async throws {
        let first = Gate(), second = Gate()
        let done = Self.done
        let reading: JSONValue = .object(["say": .string("Reading the clip."), "calls": .array([]), "done": .bool(false)])
        let a = ScriptedConnector(script: (0..<5).map { index in
            { request, model in
                let message = Self.message(request.instruction)
                if index == 0, message.contains("Tighten clip one") {
                    await first.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                if message.contains("Tighten clip two") { await second.wait() }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let choice = Choice(bound(a, "model-a"))
        let (session, clips) = try session(choice)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await until { await a.requests.count == 1 }
        let two = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) }
        try await until { await a.requests.count == 2 }
        let queued = Task { await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) }
        try await until { session.scheduler.queued.count == 1 }

        // Clip one's next check finds a key: it stops for approval while clip two still runs.
        await a.setAuthMethod("api_key")
        await first.open()
        try await until { session.approvalBanner != nil }
        let approval = try #require(session.approvalBanner)
        // Stop holds the follower, stops clip two, and makes the turn stopped for approval an ordinary stopped row (#112,
        // G9). Allow then releases only the approval: what Stop held waits for Run on, and Continue still resumes clip one.
        session.stop()
        await second.open()
        try await until { session.project.agentThread?.turns.first { $0.request.text == "Tighten clip two" }?.state == .stopped }
        #expect(await session.respond(to: approval, allow: true) == nil)
        await session.waitUntilIdle()
        _ = await (one.value, two.value, queued.value)
        #expect(await a.requests.count == 2)
        #expect(session.approvalBanner == nil && session.needsResume)
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 3)
        await session.resume()
        await session.waitUntilIdle()
        #expect(await a.requests.count == 4)
        #expect(!session.isBusy && session.approvalBanner == nil && !session.needsResume)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.first { $0.request.text == "Tighten clip one" }?.state == .kept)
        #expect(turns.first { $0.request.text == "Then trim clip one" }?.state == .kept)
    }

    @Test(.timeLimit(.minutes(5))) func aResumeWhoseNewStampWouldNotFitIsRefusedAndKeepsItsCheckpoint() async throws {
        let reading: JSONValue = .object(["say": .string("Reading the clip."), "calls": .array([]), "done": .bool(false)])
        let a = ScriptedConnector(replies: [reading])
        let b = ScriptedConnector(id: .codex, replies: [Self.done])
        let choice = Choice(bound(a, "model-a"))
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(clips.project)),
                                           shared: SharedResources.locate(), provider: { choice.current }, stepBudget: 1)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        await session.waitUntilIdle()
        var project = session.project
        var thread = try #require(project.agentThread)
        let index = try #require(thread.turns.firstIndex { $0.request.text == "Tighten clip one" })
        let turnID = thread.turns[index].id
        // The thread fills to a few bytes under its limit: the row fits as it is, a longer model name on it doesn't.
        thread.turns[index].steps = [.init(tool: "read_clip", ok: true, digest: "Read clip one", ms: 5)]
        let padding = String(repeating: "a", count: AgentThreadWire.maxBytes - 8 - (try AgentThreadWire.size(thread)))
        thread.turns[index].steps = [.init(tool: "read_clip", ok: true, digest: "Read clip one" + padding, ms: 5)]
        #expect(try AgentThreadWire.size(thread) == AgentThreadWire.maxBytes - 8)
        project.agentThread = thread
        session.updateProject(project)
        let saved = thread.turns[index]

        // The resume runs on a new agent whose stamp can't fit (#112): it's refused before anything is sent and handed back,
        // and the row keeps its last valid checkpoint.
        choice.current = bound(b, "model-b" + String(repeating: "x", count: 32))
        await session.resume()
        await session.waitUntilIdle()
        #expect(await b.requests.isEmpty)
        #expect(session.project.agentThread?.turns.first { $0.id == turnID } == saved)
        #expect(session.takeRefusedRequests().map(\.reason) == [AgentChatSession.chatFullReason])
        #expect(!session.isBusy)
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

    /// r16: a question ends its turn (#114), so nothing stays busy or bound for it. The answer is an ordinary request: it
    /// goes to the agent chosen now and carries the question.
    @Test func anAnswerGoesToTheAgentChosenNowAndCarriesTheQuestion() async throws {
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
        #expect(!session.isBusy)

        choice.current = bound(b, "model-b")
        #expect(await session.send(.init(text: "Crisp", aim: .clip(clips.clip1)), answering: question.turn) == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 1)
        #expect(await b.requests.count == 1)
        #expect(await b.requests.first?.instruction.contains("You asked: \u{201C}Pick a tone\u{201D}") == true)
        #expect(session.openQuestions.isEmpty)
    }

    /// A failure the user can do something about says so. A live check with an expired sign-in ended in "The chat step failed".
    /// The words fit the service: a plan and a local server have no key, and a service's own text (a path) stays out.
    @Test(arguments: [
        (ConnectorID.claudeCode, LLMError.cliSignedOut, "Claude Code isn't signed in. Open Terminal, run claude, and sign in. Your edits are saved."),
        (.claudeCode, .planLimit(message: "limit in /Volumes/Client/a.log"), "Claude Code reported a usage limit. Check your account's usage and billing, or pick another agent. Your edits are saved."),
        (.claudeCode, .cliNetworkUnreachable(detail: "ENOTFOUND"), "Claude Code couldn't reach its server from VoxClip. \(LLMError.cliNetworkRecovery) Your edits are saved."),
        (.codex, .rateLimited(retryAfter: nil), "Codex is limiting requests. Try again in a minute. Your edits are saved."),
        (.ollama, .rateLimited(retryAfter: 1.2), "Ollama is limiting requests. Try again in 2 s. Your edits are saved."),
        (.ollama, .contextTooLong, "This request is too large for the model. Pick a model with a larger context. Your edits are saved."),
        (.claudeCode, .cliFailed("exit 9"), "The chat step failed. The project and paid output are intact.")
    ]) func aFailedStepSaysWhatToDo(id: ConnectorID, error: LLMError, message: String) async throws {
        let connector = ScriptedConnector(id: id, script: [{ _, _ in throw error }])
        let (session, clips) = try session(Choice(bound(connector, "model-a")))
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        #expect(session.status == .failed(message))
        #expect(session.project.agentThread?.turns.first?.state == .failed)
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
