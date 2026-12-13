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

    private func waitForChecks(_ checks: Count, _ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await checks.value < count && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        let started = await checks.value
        try #require(started >= count, "Only \(started) of \(count) checks started")
    }

    @Test(.timeLimit(.minutes(1))) func aStopDuringRunOnChecksKeepsEveryRowSavedBehindRunOn() async throws {
        let first = Gate()
        let checking = Gate()
        let checks = Count()
        let done = Self.done
        let a = ScriptedConnector(script: [
            { _, model in await first.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
        ], availability: {
            // The first send's check passes; the Run on checks wait until the test lets them finish.
            if await checks.next() > 1 { await checking.wait() }
            return .ready
        })
        let (session, clips) = try session(a)
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        session.stop()
        await first.open()
        await running.value
        await session.waitUntilIdle()
        #expect(await session.send(.init(text: "Cut clip two", aim: .clip(clips.clip2))) == nil)
        #expect(session.queuedRequests.map(\.request.text) == ["Then trim clip one", "Cut clip two"])

        // Run on starts both checks; Stop lands while they run (#112). Stop holds the queue: both stay saved behind Run on.
        #expect(session.resumeQueued() == nil)
        try await waitForChecks(checks, 3)
        session.stop()
        await checking.open()
        await session.waitUntilIdle()
        #expect(session.needsResume && !session.isBusy)
        #expect(session.queuedRequests.map(\.request.text) == ["Then trim clip one", "Cut clip two"])
        let queued = session.project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text)
        #expect(queued == ["Then trim clip one", "Cut clip two"])
        #expect(session.takeRefusedRequests().isEmpty)
        #expect(await a.requests.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aFreshSendStoppedDuringItsCheckIsKeptBehindRunOn() async throws {
        let checking = Gate()
        let checks = Count()
        let a = ScriptedConnector(script: [reply(Self.done)], availability: {
            _ = await checks.next()
            await checking.wait()
            return .ready
        })
        let (session, clips) = try session(a)
        let sending = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForChecks(checks, 1)
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        session.stop()
        await checking.open()
        _ = await sending.value
        await session.waitUntilIdle()

        // Stop holds the queue and never loses input (#112): the request it caught and its follower stay saved behind
        // Run on, and the file keeps the order they were sent in.
        #expect(session.takeRefusedRequests().isEmpty)
        #expect(session.needsResume && !session.isBusy)
        #expect(session.queuedRequests.map(\.request.text) == ["Tighten clip one", "Then trim clip one"])
        #expect(session.project.agentThread?.turns.map(\.request.text) == ["Tighten clip one", "Then trim clip one"])
        #expect(await a.requests.isEmpty)
    }

    enum TerminalOutcome: String, CaseIterable, Sendable { case done, question, failed, unavailable }

    /// Stop's invariant (#112), walked through every terminal outcome: the composer's Stop lands from the save that ends
    /// the turn, with a steer still waiting. Nothing reaches the agent after it, no pause registers, the chat ends idle
    /// and unlocked, and the steer comes back on the composer line.
    @Test(.timeLimit(.minutes(1)), arguments: TerminalOutcome.allCases)
    func aStopFromTheTerminalSaveStartsNothingAndHandsBackTheSteer(_ outcome: TerminalOutcome) async throws {
        let replying = Gate()
        let checks = Count()
        let first: JSONValue = switch outcome {
        case .done: Self.done
        case .question: Self.asking
        case .failed, .unavailable: Self.reading
        }
        let a = ScriptedConnector(script: [
            { _, model in
                await replying.wait()
                if outcome == .failed { throw LLMError.badRequest(status: 400, message: "Bad request.") }
                return RawCompletion(object: first, model: model, stop: .complete)
            },
            reply(Self.done),
        ], availability: {
            // The send's own check passes; in the Unavailable case the step boundary's check finds the agent down.
            await checks.next() > 1 && outcome == .unavailable ? .unavailable(reason: "Down for a moment.") : .ready
        })
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(clips.project)),
                                           shared: SharedResources.locate(), connector: a, model: "fixture",
                                           stepBudget: outcome == .unavailable ? 2 : 1)
        var stops = 0
        session.onChange = { [unowned session] in
            guard stops == 0, let row = session.project.agentThread?.turns.first(where: { $0.request.text == "Tighten clip one" })
            else { return }
            let ended = row.state != .running && row.state != .queued
            let asked = row.state == .running && row.summary.contains("Which tone?")
            guard ended || asked else { return }
            stops += 1
            session.stop()
        }
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.steer(.init(text: "Keep the music low", aim: .clip(clips.clip1))) == nil)
        await replying.open()
        await running.value
        await session.waitUntilIdle()
        #expect(stops == 1)
        #expect(await a.requests.count == 1)
        #expect(session.openQuestions.isEmpty && !session.isBusy && session.binding == nil)
        #expect(session.queuedRequests.isEmpty)
        #expect(session.project.agentThread?.turns.contains { $0.state == .running } == false)
        #expect(session.takeRefusedRequests().map { [$0.request.text, $0.reason] }
                == [["Keep the music low", AgentChatSession.stoppedBeforeSentReason]])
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
