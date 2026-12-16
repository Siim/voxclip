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
        // Generous for a loaded 3-core runner: it returns as soon as the request arrives (r26b G5).
        let deadline = ContinuousClock.now + .seconds(60)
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

    @Test(.timeLimit(.minutes(5))) func aRevertWhileARunOnRequestRunsNeitherRequeuesNorResendsIt() async throws {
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

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        let met = await condition()
        try #require(met, "Timed out waiting for \(what)")
    }

    /// What the reverted file holds for the started request's row (SM3).
    enum FileRow: String, CaseIterable, Sendable { case absent, queued, pending, running, failed, stopped }

    /// The reload owner's invariant (#112), walked through every started state and every state the reverted file's copy of
    /// its row can be in: the request keeps exactly one row, carries on, reaches the connector once, and ends as it would
    /// have without the revert.
    @Test(.timeLimit(.minutes(5)), arguments: AgentChatSession.StartedState.allCases, FileRow.allCases)
    func aRevertKeepsEveryStartedRequestOnceAndSendsItOnce(_ state: AgentChatSession.StartedState, _ fileRow: FileRow) async throws {
        let first = Gate()
        let step = Gate()
        let checking = Gate()
        let checks = Count()
        let done = Self.done, asking = Self.asking, reading = Self.reading
        let follower: [ScriptedConnector.Reply] = switch state {
        case .approvalStopped, .resuming: [{ _, model in await step.wait(); return RawCompletion(object: reading, model: model, stop: .complete) }, reply(done)]
        case .resumable: [reply(reading), reply(done)]
        case .running: [{ _, model in await step.wait(); return RawCompletion(object: done, model: model, stop: .complete) }]
        case .checking, .promoted: [reply(done)]
        }
        let a = ScriptedConnector(script: [
            { _, model in await first.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
        ] + follower, availability: {
            let n = await checks.next()
            // Check 2 is the follower's own; check 3 is its step boundary's; check 4 is the Allow resume's.
            if (state == .checking && n == 2) || (state == .resuming && n == 4) { await checking.wait() }
            return state == .resumable && n == 3 ? .unavailable(reason: "Down for a moment.") : .ready
        })
        let (session, clips) = try session(a)
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitForRequest(a)
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        let saved = session.project
        let rowID = try #require(saved.agentThread?.turns.first { $0.request.text == "Then trim clip one" && $0.state == .queued }?.id)
        var reverted = false
        func revert() {
            reverted = true
            var file = saved
            if var thread = file.agentThread, let index = thread.turns.firstIndex(where: { $0.id == rowID }) {
                switch fileRow {
                case .absent: thread.turns.remove(at: index)
                case .queued: break
                case .pending: thread.turns[index].state = .pending
                case .running: thread.turns[index].state = .running
                case .failed: thread.turns[index].state = .failed
                case .stopped: thread.turns[index].state = .stopped
                }
                file.agentThread = thread
            }
            session.reloadProject(file)
        }

        switch state {
        case .promoted:
            session.onChange = { [unowned session] in
                guard !reverted, session.liveTurnIDs(in: .promoted).contains(rowID) else { return }
                revert()
            }
            await first.open()
        case .checking:
            await first.open()
            try await waitForChecks(checks, 2)
            revert()
            await checking.open()
        case .running:
            await first.open()
            try await waitUntil("the follower to run") { await a.requests.count == 2 }
            revert()
            await step.open()
        case .resuming:
            // r16: the paused question went (#114); an approval resume is the resume whose check a revert can land in.
            await first.open()
            try await waitUntil("the follower to run") { await a.requests.count == 2 }
            await a.setAuthMethod(CLISignIn.apiKey.rawValue)
            await step.open()
            try await waitUntil("the approval stop") { session.neededApproval != nil && !session.isRunning }
            let approval = try #require(session.neededApproval)
            let allowing = Task { await session.respond(to: approval, allow: true) }
            try await waitForChecks(checks, 4)
            revert()
            await checking.open()
            _ = await allowing.value
        case .approvalStopped:
            await first.open()
            try await waitUntil("the follower to run") { await a.requests.count == 2 }
            await a.setAuthMethod(CLISignIn.apiKey.rawValue)
            await step.open()
            try await waitUntil("the approval stop") { session.neededApproval != nil && !session.isRunning }
            let approval = try #require(session.neededApproval)
            revert()
            await session.respond(to: approval, allow: true)
        case .resumable:
            await first.open()
            await running.value
            await session.waitUntilIdle()
            revert()
            await session.resume()
        }
        await running.value
        await session.waitUntilIdle()

        #expect(reverted)
        let rows = session.project.agentThread?.turns.filter { $0.request.text == "Then trim clip one" } ?? []
        #expect(rows.count == 1 && rows.first?.id == rowID && rows.first?.state == .kept)
        #expect(session.queuedRequests.isEmpty && !session.isBusy)
        // No second copy was queued, so nothing comes back refused either.
        #expect(session.takeRefusedRequests().isEmpty)
        let expected = switch state {
        case .checking, .promoted, .running: 2
        case .resuming, .approvalStopped, .resumable: 3
        }
        #expect(await a.requests.count == expected)
    }

    @Test func aRevertRestoresAnUnheldQueueInTheFilesOrder() async throws {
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
        let saved = session.project
        let first = try #require(session.queuedRequests.first)
        #expect(session.removeQueued(id: first.id))

        // File › Revert while the queue waits unheld (#112): the file's order comes back, not the order left in memory.
        session.reloadProject(saved)
        #expect(session.queuedRequests.map(\.request.text) == ["First follow-up", "Second follow-up"])
        #expect(session.needsResume)
        session.stop()
        await gate.open()
        await running.value
        await session.waitUntilIdle()
        #expect(await a.requests.count == 1)
    }

    /// r16: a question ends its turn (#114), so a revert to the file saved before the first chat takes the turn with it: no
    /// card is left, and the next send is an ordinary request.
    @Test(.timeLimit(.minutes(5))) func aRevertToAFileWithNoChatLeavesNoQuestion() async throws {
        let a = ScriptedConnector(replies: [Self.asking, Self.done])
        let (session, clips) = try session(a)
        let beforeChat = session.project
        #expect(beforeChat.agentThread == nil)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        #expect(session.openQuestions.count == 1)

        session.reloadProject(beforeChat)
        #expect(session.project.agentThread?.turns.isEmpty ?? true)
        #expect(session.openQuestions.isEmpty)
        #expect(await session.send(.init(text: "Crisp", aim: .clip(clips.clip1))) == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 2)
        #expect(await a.requests.last?.instruction.contains("You asked:") == false)
    }

    @Test(.timeLimit(.minutes(5))) func savedRequestsTakeTheirOrderFromTheFileBeforeAnyNewSend() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Saved A", aim: .clip(clips.clip1)),
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        let a = ScriptedConnector(script: [], availability: { .unavailable(reason: "Down for a moment.") })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: a, model: "fixture")
        #expect(await session.send(.init(text: "New B", aim: .clip(clips.clip1))) == nil)
        #expect(session.queuedRequests.map(\.request.text) == ["Saved A", "New B"])

        // Both checks fail, B's first or not: the hand-back keeps the file's order ahead of the new send (#112).
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().map(\.request.text) == ["Saved A", "New B"])
    }

    /// r16 (decision 1): a question ends its turn (#114), so nothing is busy while it is open and Stop has nothing to end:
    /// the turn stays as it ended and the question stays open.
    @Test func aQuestionEndsItsTurnSoStopLeavesItOpen() async throws {
        let a = ScriptedConnector(script: [reply(Self.asking)])
        let (session, clips) = try session(a)
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        #expect(session.openQuestions.count == 1 && !session.isBusy && session.binding == nil)
        let ended = try #require(session.project.agentThread?.turns.first)

        session.stop()
        #expect(session.openQuestions.count == 1)
        #expect(!session.isBusy && session.binding == nil)
        #expect(session.project.agentThread?.turns.first == ended)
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

    @Test(.timeLimit(.minutes(5))) func aStopDuringRunOnChecksKeepsEveryRowSavedBehindRunOn() async throws {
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

    @Test(.timeLimit(.minutes(5))) func aFreshSendStoppedDuringItsCheckIsKeptBehindRunOn() async throws {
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
    @Test(.timeLimit(.minutes(5)), arguments: TerminalOutcome.allCases)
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

    @Test(.timeLimit(.minutes(5))) func aCheckThatFailsHandsBackItsQueuedRequestAndTheNextRuns() async throws {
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
