import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// One Stop reaches idle, and nothing goes out after it (#112). Windows runs the same cases.
@Suite(.offlineFixtures) @MainActor struct AgentChatStopTests {
    private struct Clips: Decodable { let project: String; let clip1: String; let clip2: String }
    private static let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
    private static let reading: JSONValue = .object(["say": .string("Reading the clip."), "calls": .array([]), "done": .bool(false)])
    private static let asking: JSONValue = .object([
        "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
        "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
    ])

    private actor Gate {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
        func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    private actor Count { var value = 0; func next() -> Int { value += 1; return value } }

    private func session(_ connector: ScriptedConnector) throws -> (AgentChatSession, Clips) {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        return (session, clips)
    }

    private func reply(_ object: JSONValue) -> ScriptedConnector.Reply {
        { _, model in RawCompletion(object: object, model: model, stop: .complete) }
    }

    private func waitForRequest(_ connector: ScriptedConnector) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await connector.requests.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(await !connector.requests.isEmpty, "The first request never reached its connector")
    }

    @Test func oneStopReachesIdleAndHoldsTheQueuedFollower() async throws {
        let gate = Gate()
        let done = Self.done
        let a = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            reply(Self.done),
        ])
        let (session, clips) = try session(a)
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        #expect(session.queuedRequests.map(\.request.text) == ["Then trim clip one"])

        // One press: the running request stops, and its follower stays saved behind Run on instead of starting on A.
        session.stop()
        await gate.open()
        await first.value
        await session.waitUntilIdle()
        #expect(await a.requests.count == 1)
        #expect(!session.isBusy && session.binding == nil)
        #expect(session.needsResume)
        #expect(session.queuedRequests.map(\.request.text) == ["Then trim clip one"])
    }

    @Test func aDocumentReloadMatchesTheHeldQueueToTheFilesSavedRows() async throws {
        let gate = Gate()
        let done = Self.done
        let a = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            reply(Self.done),
        ])
        let (session, clips) = try session(a)
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        session.stop()
        await gate.open()
        await first.value
        await session.waitUntilIdle()
        let withRow = session.project
        let held = try #require(session.queuedRequests.first)
        #expect(session.removeQueued(id: held.id))
        let withoutRow = session.project
        #expect(session.queuedRequests.isEmpty && !session.needsResume)

        // File › Revert to the version that still has the row (#112): it comes back held behind Run on, and nothing sends.
        session.reloadProject(withRow)
        #expect(session.queuedRequests.map(\.request.text) == ["Then trim clip one"])
        #expect(session.needsResume && !session.isBusy)
        // Reverting to the version without it takes it out of the queue, so Run on can't send it.
        session.reloadProject(withoutRow)
        #expect(session.queuedRequests.isEmpty && !session.needsResume)
        #expect(await a.requests.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aRevertWhileARunOnRequestRunsNeitherRequeuesNorResendsIt() async throws {
        let first = Gate()
        let second = Gate()
        let done = Self.done
        let a = ScriptedConnector(script: [
            { _, model in await first.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in await second.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let (session, clips) = try session(a)
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        session.stop()
        await first.open()
        await running.value
        await session.waitUntilIdle()
        let saved = session.project
        #expect(saved.agentThread?.turns.contains { $0.request.text == "Then trim clip one" && $0.state == .queued } == true)

        // Run on, then File › Revert to the version that still has that row queued, while the request runs (#112).
        #expect(session.resumeQueued() == nil)
        let deadline = ContinuousClock.now + .seconds(10)
        while await a.requests.count < 2 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        session.reloadProject(saved)
        #expect(session.queuedRequests.isEmpty && !session.needsResume)
        #expect(session.project.agentThread?.turns.contains { $0.request.text == "Then trim clip one" && $0.state == .queued } == false)
        await second.open()
        await session.waitUntilIdle()
        #expect(await a.requests.count == 2)
        #expect(session.queuedRequests.isEmpty && !session.needsResume && !session.isBusy)
    }

    @Test func aRevertRestoresTheHeldQueueInTheFilesOrder() async throws {
        let gate = Gate()
        let done = Self.done
        let a = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let (session, clips) = try session(a)
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.send(.init(text: "First follow-up", aim: .clip(clips.clip1))) == nil)
        #expect(await session.send(.init(text: "Second follow-up", aim: .clip(clips.clip1))) == nil)
        session.stop()
        await gate.open()
        await running.value
        await session.waitUntilIdle()
        let both = session.project
        let firstHeld = try #require(session.queuedRequests.first { $0.request.text == "First follow-up" })
        #expect(session.removeQueued(id: firstHeld.id))
        #expect(session.queuedRequests.map(\.request.text) == ["Second follow-up"])

        // Reverting brings the removed request back where the file has it, ahead of the one it came before (#112).
        session.reloadProject(both)
        #expect(session.queuedRequests.map(\.request.text) == ["First follow-up", "Second follow-up"])
        #expect(session.needsResume && !session.isBusy)
        #expect(await a.requests.count == 1)
    }

    @Test func oneStopEndsAnOpenQuestionToo() async throws {
        let a = ScriptedConnector(script: [reply(Self.asking)])
        let (session, clips) = try session(a)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        #expect(session.openQuestions.count == 1 && session.isBusy)

        session.stop()
        #expect(session.openQuestions.isEmpty)
        #expect(!session.isBusy && session.binding == nil)
        #expect(session.project.agentThread?.turns.first?.state == .stopped)
    }

    @Test func aStopHandsBackASteerItCaughtBeforeItWentOut() async throws {
        let gate = Gate()
        let reading = Self.reading
        let a = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: reading, model: model, stop: .complete) },
        ])
        let (session, clips) = try session(a)
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.steer(.init(text: "Keep the pause", aim: .clip(clips.clip1))) == nil)

        session.stop()
        await gate.open()
        await first.value
        await session.waitUntilIdle()
        // The steer never went out: it comes back on the composer line instead of vanishing.
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == ["Keep the pause"])
        #expect(refused.map(\.reason) == [AgentChatSession.stoppedBeforeSentReason])
        #expect(await a.requests.count == 1)
    }

    @Test func aStopWhileTheRequestIsBuiltSendsNothing() async throws {
        let a = ScriptedConnector(script: [reply(Self.done)])
        let (session, clips) = try session(a)
        // The review level is read while the step's request and its digest are built: the creator stops right then.
        session.readReviewLevel = { [weak session] in
            session?.stop()
            return .balanced
        }
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        await session.waitUntilIdle()
        #expect(await a.requests.isEmpty)
        #expect(session.project.agentThread?.turns.first?.state == .stopped)
    }

    @Test(.timeLimit(.minutes(1))) func aCheckThatFailsHandsBackItsQueuedRequestAndTheNextRuns() async throws {
        let first = Gate()
        let checks = Count()
        let done = Self.done
        let a = ScriptedConnector(script: [
            { _, model in await first.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            reply(Self.done),
        ], availability: {
            // The first follower's check finds the agent down for a moment; the next one's finds it back.
            await checks.next() == 2 ? .unavailable(reason: "Down for a moment.") : .ready
        })
        let (session, clips) = try session(a)
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        #expect(await session.send(.init(text: "Then cut the intro", aim: .clip(clips.clip1))) == nil)
        await first.open()
        await running.value
        await session.waitUntilIdle()

        // The saved request whose check failed comes back with a reason (#112); the next one still runs.
        #expect(session.takeRefusedRequests().map { [$0.request.text, $0.reason] }
                == [["Then trim clip one", AgentChatSession.checkFailedReason]])
        #expect(await a.requests.count == 2)
        #expect(session.project.agentThread?.turns.contains { $0.request.text == "Then trim clip one" } == false)
    }

    @Test func aStopDuringAStepCheckNeverWaitsForApproval() async throws {
        let entered = Gate()
        let release = Gate()
        let checks = Count()
        let a = ScriptedConnector(script: [reply(Self.reading), reply(Self.done)], availability: {
            // The second step's check waits until the test has stopped the turn.
            if await checks.next() == 2 {
                await entered.open()
                await release.wait()
            }
            return .ready
        })
        let (session, clips) = try session(a)
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        await entered.wait()
        // The check will now find metered billing, but the creator stopped the turn while it ran.
        await a.setAuthMethod("api_key")
        session.stop()
        await release.open()
        await first.value
        await session.waitUntilIdle()
        #expect(session.approvalBanner == nil && session.neededApproval == nil)
        #expect(session.project.agentThread?.turns.first?.state == .stopped)
        #expect(await a.requests.count == 1)
    }
}
