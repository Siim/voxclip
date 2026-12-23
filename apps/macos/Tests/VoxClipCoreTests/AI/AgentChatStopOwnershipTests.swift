import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Stop's ownership (#112, round 13): one stop epoch and one gate at a short list of points, and every notifying save
/// after its owner's transition. Each table case presses the composer's Stop once from inside one notification the
/// notify-site audit lists. Windows runs the same cases.
@Suite(.offlineFixtures) @MainActor struct AgentChatStopOwnershipTests {
    private struct Clips: Decodable { let project: String; let clip1: String; let clip2: String; let clip3: String }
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
    private actor Counts { var values: [String: Int] = [:]; func next(_ key: String) -> Int { values[key, default: 0] += 1; return values[key]! } }

    private func session(_ connector: ScriptedConnector, stepBudget: Int = 8) throws -> (AgentChatSession, Clips) {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           stepBudget: stepBudget)
        return (session, clips)
    }

    private func reply(_ object: JSONValue) -> ScriptedConnector.Reply {
        { _, model in RawCompletion(object: object, model: model, stop: .complete) }
    }

    private func gated(_ gate: Gate, _ object: JSONValue) -> ScriptedConnector.Reply {
        { _, model in await gate.wait(); return RawCompletion(object: object, model: model, stop: .complete) }
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        let met = await condition()
        try #require(met, "Timed out waiting for \(what)")
    }

    private func refused(_ session: AgentChatSession) -> [[String]] {
        session.takeRefusedRequests().map { [$0.request.text, $0.reason] }
    }

    /// What every case holds once the chat settles: no approval stop registered, no phantom queue entry (Run on is offered
    /// only over a row the creator can see), and the chat idle with its agent unpinned.
    private func expectSettled(_ session: AgentChatSession, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(session.liveTurnIDs(in: .approvalStopped).isEmpty, sourceLocation: sourceLocation)
        #expect(!session.needsResume || !session.queuedRequests.isEmpty, sourceLocation: sourceLocation)
        #expect(!session.isBusy && session.binding == nil, sourceLocation: sourceLocation)
        #expect(session.project.agentThread?.turns.contains { $0.state == .running } != true, sourceLocation: sourceLocation)
    }

    enum NotifySite: String, CaseIterable, Sendable {
        // r16: stopPausedSave and endAnsweringSave went with the paused question (#114: a question ends its turn).
        case answerAccepted, admissionSave, steerConversionSave, approvalStopSave, resume, runOn, sendQueuedRowSave
    }

    /// The notify-site table (#112): the composer's Stop, pressed once from inside each notification. Nothing reaches the
    /// connector after it, no approval stop registers, no phantom queue entry is left, nothing is lost (a request
    /// that hadn't started is a held row, any other input is in the quote), and the chat ends idle and unlocked.
    @Test(.timeLimit(.minutes(5)), arguments: NotifySite.allCases)
    func aStopFromEveryNotifySiteStartsNothingAndLosesNothing(_ site: NotifySite) async throws {
        let release = Gate()
        let script: [ScriptedConnector.Reply] = switch site {
        case .answerAccepted: [reply(Self.asking), reply(Self.done), reply(Self.done)]
        case .admissionSave: [reply(Self.done)]
        case .steerConversionSave: [gated(release, Self.done), reply(Self.done), reply(Self.done)]
        case .approvalStopSave: [gated(release, Self.reading), reply(Self.done)]
        case .resume: [reply(Self.reading), reply(Self.done)]
        case .runOn, .sendQueuedRowSave: [gated(release, Self.done), reply(Self.done)]
        }
        let a = ScriptedConnector(script: script)
        let budget = switch site { case .steerConversionSave, .resume: 1; case .approvalStopSave: 2; default: 8 }
        let (session, clips) = try session(a, stepBudget: budget)
        var stops = 0
        var armed = false
        func stopOnce() {
            guard stops == 0 else { return }
            stops += 1
            session.stop()
        }
        func row(_ text: String) -> AgentTurn? { session.project.agentThread?.turns.first { $0.request.text == text } }

        switch site {
        case .answerAccepted:
            await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
            let question = try #require(session.openQuestions.first)
            // r16: an answer is an ordinary request (#114). Stopped during its check, it is a held row that keeps its
            // question: the card stays open and the answer waits behind Run on.
            #expect(await session.send(.init(text: "Crisp", aim: .clip(clips.clip1)), answering: question.turn,
                                       onAccepted: { stopOnce() }) == nil)
            await session.waitUntilIdle()
            #expect(await a.requests.count == 1)
            #expect(session.openQuestions.map(\.turn) == [question.turn])
            #expect(session.isAnswerWaiting(for: question.turn))
            #expect(session.queuedRequests.map(\.request.text) == ["Crisp"] && session.needsResume)
            #expect(refused(session).isEmpty)
        case .admissionSave:
            session.onChange = { if row("Tighten clip one")?.state == .running { stopOnce() } }
            await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
            await session.waitUntilIdle()
            // Started means admitted: its row ends stopped, and its request comes back in the quote (R4).
            #expect(await a.requests.isEmpty)
            #expect(row("Tighten clip one")?.state == .stopped)
            #expect(refused(session) == [["Tighten clip one", AgentChatSession.stoppedBeforeSentReason]])
        case .steerConversionSave:
            session.onChange = { if row("Keep the music low")?.state == .queued { stopOnce() } }
            let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
            try await waitUntil("the request") { await a.requests.count == 1 }
            #expect(await session.steer(.init(text: "Keep the music low", aim: .clip(clips.clip1))) == nil)
            #expect(await session.steer(.init(text: "And trim the pause", aim: .clip(clips.clip1))) == nil)
            await release.open()
            await running.value
            await session.waitUntilIdle()
            // The steer saved before Stop stays a held row; the rest come back in the quote (R5).
            #expect(await a.requests.count == 1)
            #expect(session.queuedRequests.map(\.request.text) == ["Keep the music low"] && session.needsResume)
            #expect(refused(session) == [["And trim the pause", AgentChatSession.stoppedBeforeSentReason]])
        case .approvalStopSave:
            // The step boundary's check finds key billing: the turn stops for approval, and Stop lands in that save (G9).
            session.onChange = { if row("Tighten clip one")?.state == .stopped { stopOnce() } }
            let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
            try await waitUntil("the request") { await a.requests.count == 1 }
            await a.setAuthMethod(CLISignIn.apiKey.rawValue)
            await release.open()
            await running.value
            await session.waitUntilIdle()
            #expect(await a.requests.count == 1)
            #expect(session.approvalBanner == nil)
            // Continue survives: it is the creator's own later action (CW14).
            let turnID = try #require(row("Tighten clip one")?.id)
            #expect(session.liveTurnIDs(in: .resumable) == [turnID])
        case .resume:
            await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
            await session.waitUntilIdle()
            session.onChange = { if armed { stopOnce() } }
            armed = true
            await session.resume()
            await session.waitUntilIdle()
            #expect(await a.requests.count == 1)
        case .runOn:
            let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
            try await waitUntil("the request") { await a.requests.count == 1 }
            #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
            session.stop()
            await release.open()
            await running.value
            await session.waitUntilIdle()
            session.onChange = { if armed { stopOnce() } }
            armed = true
            #expect(session.resumeQueued() == nil)
            await session.waitUntilIdle()
            #expect(await a.requests.count == 1)
            #expect(session.queuedRequests.map(\.request.text) == ["Then trim clip one"] && session.needsResume)
        case .sendQueuedRowSave:
            session.onChange = { if row("Then trim clip one")?.state == .queued { stopOnce() } }
            let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
            try await waitUntil("the request") { await a.requests.count == 1 }
            #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
            await release.open()
            await running.value
            await session.waitUntilIdle()
            #expect(await a.requests.count == 1)
            #expect(session.queuedRequests.map(\.request.text) == ["Then trim clip one"] && session.needsResume)
        }
        #expect(stops == 1)
        expectSettled(session)
    }

    /// close() is the strongest stop (R9): closed from inside the first steer's save, the chat converts no more steers and
    /// makes no connector call.
    @Test(.timeLimit(.minutes(5))) func aCloseFromTheSteerConversionSaveMakesNoConnectorCall() async throws {
        let release = Gate()
        let a = ScriptedConnector(script: [gated(release, Self.done), reply(Self.done), reply(Self.done)])
        let (session, clips) = try session(a, stepBudget: 1)
        var closed = false
        session.onChange = {
            guard !closed, session.project.agentThread?.turns.contains(where: { $0.state == .queued }) == true else { return }
            closed = true
            session.close()
        }
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("the request") { await a.requests.count == 1 }
        #expect(await session.steer(.init(text: "Keep the music low", aim: .clip(clips.clip1))) == nil)
        #expect(await session.steer(.init(text: "And trim the pause", aim: .clip(clips.clip1))) == nil)
        await release.open()
        await running.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(closed)
        #expect(await a.requests.count == 1)
        #expect(!session.isBusy && session.queuedRequests.isEmpty)
    }

    /// A row Stop is the run's own flag, never the epoch (CM4): from the terminal save of a turn with a steer waiting, or of
    /// one asking a question, it ends that turn, hands the steer back, and frees its slot for the next request.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func aRowStopFromTheTerminalSaveStopsOnlyThatTurn(_ asks: Bool) async throws {
        let release = Gate()
        let a = ScriptedConnector(script: [gated(release, asks ? Self.asking : Self.done), reply(Self.done)])
        let (session, clips) = try session(a, stepBudget: 1)
        var stops = 0
        session.onChange = {
            guard stops == 0, let row = session.project.agentThread?.turns.first(where: { $0.request.text == "Tighten clip one" })
            else { return }
            guard row.state != .running && row.state != .queued || asks && row.summary.contains("Which tone?") else { return }
            stops += 1
            session.stop(turnID: row.id)
        }
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("the request") { await a.requests.count == 1 }
        #expect(await session.steer(.init(text: "Keep the music low", aim: .clip(clips.clip1))) == nil)
        #expect(await session.send(.init(text: "Cut clip two", aim: .clip(clips.clip2))) == nil)
        await release.open()
        await running.value
        await session.waitUntilIdle()
        #expect(stops == 1)
        #expect(session.openQuestions.isEmpty)
        #expect(refused(session) == [["Keep the music low", AgentChatSession.stoppedBeforeSentReason]])
        // The other clip's request still ran: a row Stop holds nothing.
        #expect(await a.requests.count == 2)
        expectSettled(session)
    }

    /// G6: a revert from the admission save. The request that was being admitted is sent exactly once, and no saved copy of
    /// it waits behind Run on.
    @Test(.timeLimit(.minutes(5))) func aRevertFromTheAdmissionSaveSendsTheRequestOnce() async throws {
        let release = Gate()
        let a = ScriptedConnector(script: [gated(release, Self.done), reply(Self.done), reply(Self.done)])
        let (session, clips) = try session(a)
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("the request") { await a.requests.count == 1 }
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        let saved = session.project
        var reverted = false
        session.onChange = {
            guard !reverted, session.project.agentThread?.turns.first(where: { $0.request.text == "Then trim clip one" })?.state == .running
            else { return }
            reverted = true
            session.reloadProject(saved)
        }
        await release.open()
        await running.value
        await session.waitUntilIdle()
        #expect(reverted)
        #expect(session.queuedRequests.isEmpty && !session.needsResume)
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 2)
    }

    /// SM6: Run on pressed while a check Stop caught is still unwinding. That request runs once, nothing is dropped, and no
    /// second Run on is needed.
    @Test(.timeLimit(.minutes(5))) func aRunOnDuringAStopCaughtCheckStartsItOnceWithoutASecondRunOn() async throws {
        let checking = Gate()
        let checks = Count()
        let a = ScriptedConnector(script: [reply(Self.done), reply(Self.done)], availability: {
            if await checks.next() == 1 { await checking.wait() }
            return .ready
        })
        let (session, clips) = try session(a)
        let sending = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("the first check") { await checks.value >= 1 }
        #expect(await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1))) == nil)
        session.stop()
        #expect(session.needsResume)
        #expect(session.resumeQueued() == nil)
        await checking.open()
        _ = await sending.value
        try await waitUntil("both requests") { await a.requests.count == 2 }
        await session.waitUntilIdle()
        #expect(!session.needsResume && session.queuedRequests.isEmpty)
        #expect(session.takeRefusedRequests().isEmpty)
        #expect(session.project.agentThread?.turns.map(\.request.text) == ["Tighten clip one", "Then trim clip one"])
    }

    /// R11: Run on is offered only over a row the creator can see. Removing the last one ends the hold, and a Continue held
    /// behind it is dropped, as Stop drops one: its turn stays stopped and never reaches the connector. (On the Mac a
    /// Continue can be held only while nothing is busy, where Stop is a no-op, so this is how a held Continue ends.)
    @Test(.timeLimit(.minutes(5))) func removingTheLastRowEndsTheHoldAndDropsAHeldContinue() async throws {
        let first = Gate()
        let a = ScriptedConnector(script: [gated(first, Self.reading), reply(Self.done), reply(Self.done)])
        let (session, clips) = try session(a, stepBudget: 1)
        let tighten = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("the first request") { await a.requests.count == 1 }
        // Key billing: the request queued behind it waits for approval, and Not Now holds it behind Run on.
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await session.send(.init(text: "Then trim clip one", aim: .clip(clips.clip1)))
        await first.open()
        await tighten.value
        try await waitUntil("the approval banner") { session.approvalBanner != nil }
        let approval = try #require(session.approvalBanner)
        #expect(await session.respond(to: approval, allow: false) == nil)
        await session.resume()
        #expect(session.needsResume)
        // The held Continue shows as its own row; the request is the last row the creator can remove.
        let row = try #require(session.queuedRequests.first { $0.request.text == "Then trim clip one" })
        #expect(session.removeQueued(id: row.id))
        #expect(!session.needsResume && !session.isBusy)
        await a.setAuthMethod(CLISignIn.plan.rawValue)
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 1)
        #expect(session.project.agentThread?.turns.first { $0.request.text == "Tighten clip one" }?.state == .stopped)
    }

    /// G9, the second timing: Stop one tick after a turn stopped for approval, while another clip keeps the chat busy. A
    /// later Allow revives neither, and once the creator sent something new Continue takes neither.
    @Test(.timeLimit(.minutes(5))) func aStopAfterAnApprovalStopKeepsAllowFromRevivingIt() async throws {
        let first = Gate()
        let other = Gate()
        let a = ScriptedConnector(script: [gated(first, Self.reading), gated(other, Self.done), reply(Self.done), reply(Self.done)])
        let (session, clips) = try session(a, stepBudget: 2)
        let tighten = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("the first request") { await a.requests.count == 1 }
        let busy = Task { await session.send(.init(text: "Cut clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("the other clip's request") { await a.requests.count == 2 }
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await first.open()
        await tighten.value
        try await waitUntil("the approval stop") { !session.liveTurnIDs(in: .approvalStopped).isEmpty }
        session.stop()
        await other.open()
        await busy.value
        await session.waitUntilIdle()
        let tightenID = try #require(session.project.agentThread?.turns.first { $0.request.text == "Tighten clip one" }?.id)
        #expect(session.liveTurnIDs(in: .approvalStopped).isEmpty)
        #expect(session.liveTurnIDs(in: .resumable) == [tightenID])

        // A later request asks for approval; Allow runs it and nothing from before the Stop.
        #expect(await session.send(.init(text: "Trim clip two", aim: .clip(clips.clip2))) == nil)
        let approval = try #require(session.approvalBanner)
        #expect(await session.respond(to: approval, allow: true) == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.count == 3)
        // The creator moved past the stopped turn: Continue takes nothing.
        await session.resume()
        await session.waitUntilIdle()
        #expect(await a.requests.count == 3)
    }

    /// G10: an approval hold and a Stop hold at once. A row's Allow for the held binding releases the approval only; what
    /// Stop held waits for Run on.
    @Test(.timeLimit(.minutes(5))) func aRowAllowDuringAStopHoldRunsNothingStopHeld() async throws {
        let firstCheck = Gate()
        let secondCheck = Gate()
        let checks = Count()
        let a = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, script: [reply(Self.done), reply(Self.done)], availability: {
            if await checks.next() == 1 { await firstCheck.wait() } else { await secondCheck.wait() }
            return .ready
        })
        let (session, clips) = try session(a)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        let two = Task { await session.send(.init(text: "Cut clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("both checks") { await checks.value >= 2 }
        await firstCheck.open()
        try await waitUntil("the approval hold") { session.neededApproval != nil }
        session.stop()
        await secondCheck.open()
        _ = await one.value
        _ = await two.value
        await session.waitUntilIdle()
        let approval = try #require(session.approvalBanner)
        let binding = AgentChatBinding(connectorID: .claudeCode, model: "fixture")
        try #require(binding.key == approval.bindingKey)

        #expect(session.allow(binding) == nil)
        await session.waitUntilIdle()
        #expect(session.isApproved(binding) && session.approvalBanner == nil)
        #expect(await a.requests.isEmpty)
        #expect(session.needsResume && session.queuedRequests.count == 2)
    }

    /// CW3 with R1: the thread is held for X, the picker moved to Y, and X's row is allowed. The hold ends as Not Now ends
    /// it, the reason comes back for the row, X's own key is approved for its price, and nothing is stranded.
    @Test(.timeLimit(.minutes(5))) func aRowAllowAfterTheAgentChangedEndsTheHoldAndApprovesItsOwnKey() async throws {
        final class Choice { var current: AgentChatProvision; init(_ current: AgentChatProvision) { self.current = current } }
        let a = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, replies: [Self.done])
        let b = ScriptedConnector(id: .codex, replies: [Self.done])
        let x = AgentChatBinding(connectorID: a.id, model: "model-a")
        let choice = Choice(.bound(x, a))
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(clips.project)),
                                           shared: SharedResources.locate(), provider: { choice.current })
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        #expect(session.approvalBanner?.bindingKey == x.key)
        choice.current = .bound(AgentChatBinding(connectorID: b.id, model: "model-b"), b)

        #expect(session.allow(x) == AgentChatSession.agentChangedReason)
        #expect(session.approvalBanner == nil && session.neededApproval == nil)
        #expect(session.isApproved(x))
        #expect(session.needsResume && session.queuedRequests.map(\.request.text) == ["Tighten clip one"])
        #expect(session.resumeQueued(binding: AgentChatBinding(connectorID: b.id, model: "model-b").key) == nil)
        await session.waitUntilIdle()
        #expect(await a.requests.isEmpty)
        #expect(await b.requests.count == 1)
    }

    /// Continue for a write-held turn takes that turn alone: a later turn that failed after it went out, or ran out of steps,
    /// stays where the creator left it once something else finished.
    @Test(.timeLimit(.minutes(5)), arguments: [true, false])
    func continueForAHeldTurnTakesNoTurnTheCreatorMovedPast(laterFails: Bool) async throws {
        let sent = Counts()
        let reading = Self.reading
        let done = Self.done
        let script: [ScriptedConnector.Reply] = (0..<8).map { _ in
            { request, model in
                let message = request.instruction.components(separatedBy: "CURRENT USER MESSAGE AND CONTEXT (data)\n")[1]
                    .components(separatedBy: "\n")[0]
                let text = try #require(["Hold clip one", "Tighten clip two", "Finish clip two"].first { message.contains($0) })
                let call = await sent.next(text)
                if text == "Tighten clip two", laterFails { throw LLMError.server(status: 500) }
                return RawCompletion(object: text != "Finish clip two" && call == 1 ? reading : done, model: model, stop: .complete)
            }
        }
        let (session, clips) = try session(ScriptedConnector(script: script), stepBudget: 1)
        await session.send(.init(text: "Hold clip one", aim: .clip(clips.clip1)))
        await session.waitUntilIdle()
        session.writeReason = { "Missing" }
        await session.resume()
        await session.waitUntilIdle()
        session.writeReason = nil
        await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2)))
        await session.waitUntilIdle()
        await session.send(.init(text: "Finish clip two", aim: .clip(clips.clip2)))
        await session.waitUntilIdle()
        for _ in 0..<2 {
            await session.resume()
            await session.waitUntilIdle()
            #expect(await sent.values == ["Hold clip one": 2, "Tighten clip two": 1, "Finish clip two": 1])
        }
    }

    /// CW14: Continue survives a Stop that lands in the terminal save of a turn that ran out of steps.
    @Test(.timeLimit(.minutes(5))) func aContinueSurvivesAStopInTheTerminalSave() async throws {
        let a = ScriptedConnector(replies: [Self.reading, Self.done])
        let (session, clips) = try session(a, stepBudget: 1)
        var stops = 0
        session.onChange = {
            guard stops == 0, let row = session.project.agentThread?.turns.first, row.state != .running && row.state != .queued
            else { return }
            stops += 1
            session.stop()
        }
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        await session.waitUntilIdle()
        let turnID = try #require(session.project.agentThread?.turns.first?.id)
        #expect(stops == 1)
        #expect(session.liveTurnIDs(in: .resumable) == [turnID])
        await session.resume()
        await session.waitUntilIdle()
        #expect(await a.requests.count == 2)
    }

    /// M3: a saved row its check refused, then a revert to the version that still has it. The file wins: the row comes back
    /// held and its refusal not yet handed back goes, so the request is never both quoted and runnable.
    @Test(.timeLimit(.minutes(5))) func aRevertThatBringsBackARefusedRowDropsItsRefusal() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Saved A", aim: .clip(clips.clip1)),
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        let a = ScriptedConnector(script: [], availability: { .unavailable(reason: "Down for a moment.") })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: a, model: "fixture")
        let saved = session.project
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(session.queuedRequests.isEmpty)
        session.reloadProject(saved)
        #expect(session.queuedRequests.map(\.request.text) == ["Saved A"])
        #expect(session.takeRefusedRequests().isEmpty)
    }

    /// G7, r21 A1: a revert never renumbers. A request removed from the queue comes back with the number it was accepted
    /// with, so the rebuilt queue and the quote list the requests in the order they were accepted.
    @Test(.timeLimit(.minutes(5))) func aRevertKeepsTheRebuiltQueueInAcceptanceOrder() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let created = Date(timeIntervalSince1970: 1_795_790_000)
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: created, request: .init(text: "Saved A", aim: .clip(clips.clip1)),
                      connector: "claude-code", model: "fixture", state: .queued),
            AgentTurn(id: "t2", createdAt: created, request: .init(text: "Saved B", aim: .clip(clips.clip1)),
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        let a = ScriptedConnector(script: [], availability: { .unavailable(reason: "Down for a moment.") })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: a, model: "fixture")
        let saved = session.project
        #expect(session.removeQueued(id: try #require(session.queuedRequests.first).id))
        session.reloadProject(saved)
        #expect(session.queuedRequests.map(\.request.text) == ["Saved A", "Saved B"])
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().map(\.request.text) == ["Saved A", "Saved B"])
    }

    /// r18 (S8): a reopened held queue A1, A2 on Clip 1 and B on Clip 2. Run on promotes A1 and B past A2, which waits behind
    /// A1. While both check, the saved rows the session lists for a restore keep the order they were accepted in, so an
    /// Undo then never rewrites the file as A1, B, A2.
    @Test(.timeLimit(.minutes(5))) func checksPromotedPastAWaitingRequestKeepTheSavedOrder() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let created = Date(timeIntervalSince1970: 1_795_790_000)
        func saved(_ id: String, _ text: String, _ clip: String) -> AgentTurn {
            AgentTurn(id: id, createdAt: created, request: .init(text: text, aim: .clip(clip)), connector: "claude-code", model: "fixture",
                      state: .queued)
        }
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            saved("a1", "Saved A1", clips.clip1), saved("a2", "Saved A2", clips.clip1), saved("b", "Saved B", clips.clip2),
        ])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let done = Self.done
        let finish: ScriptedConnector.Reply = { _, model in .init(object: done, model: model, stop: .complete) }
        let a = ScriptedConnector(script: [finish, finish, finish], availability: {
            started.yield(())
            for await _ in released { break }
            return .ready
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: a, model: "fixture")
        #expect(session.queuedTurnIDs == ["a1", "a2", "b"])
        #expect(session.resumeQueued() == nil)
        var checks = entered.makeAsyncIterator()
        _ = await checks.next()
        _ = await checks.next()
        #expect(session.queuedTurnIDs == ["a1", "a2", "b"])
        release.finish()
        await session.waitUntilIdle()
        #expect(await a.requests.count == 3)
    }

    /// r19 (W4), r20 (Z3): converted steers keep their place in acceptance order. On Clip 1, R1 runs and B is queued behind
    /// it; R2 runs on Clip 2. Two steers R1 ends without taking, A1 and A2, become requests at their steers' places, behind
    /// B, which was accepted first. While B checks beside R2, the saved order is B, A1, A2; the restored file keeps it, and a
    /// reopen with Run on sends them in that order.
    @Test(.timeLimit(.minutes(5))) func convertedSteersKeepTheirPlaceInTheSavedAndReopenedOrder() async throws {
        let r1 = Gate(), r2 = Gate(), check = Gate()
        let checks = Count()
        let (entered, checking) = AsyncStream<Void>.makeStream()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            let text = Self.message(request)
            if text.contains("Tighten clip one") { await r1.wait() }
            if text.contains("Tighten clip two") { await r2.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        // The first check after R1's steers became requests is B's: it waits.
        let box = SessionBox()
        let a = ScriptedConnector(script: Array(repeating: reply, count: 6), availability: {
            let converted = await MainActor.run { box.session?.project.agentThread?.turns.contains { $0.request.text == "Keep the music low" } == true }
            if converted, await checks.next() == 1 {
                checking.yield(())
                await check.wait()
            }
            return .ready
        })
        // One step each, so R1 ends without taking its steers.
        let (session, clips) = try session(a, stepBudget: 1)
        box.session = session
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await a.requests.count == 1 }
        let queued = Task { await session.send(.init(text: "Then trim the ending", aim: .clip(clips.clip1))) }
        try await waitUntil("B queued") { session.queuedRequests.count == 1 }
        let parallel = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("R2") { await a.requests.count == 2 }
        #expect(await session.steer(.init(text: "Keep the music low", aim: .clip(clips.clip1))) == nil)
        #expect(await session.steer(.init(text: "And trim the pause", aim: .clip(clips.clip1))) == nil)
        await r1.open()
        for await _ in entered { break }
        func texts(_ ids: [String], in project: Project) -> [String] {
            ids.compactMap { id in project.agentThread?.turns.first { $0.id == id }?.request.text }
        }
        let order = ["Then trim the ending", "Keep the music low", "And trim the pause"]
        #expect(texts(session.queuedTurnIDs, in: session.project) == order)
        // An Undo writes the saved queued rows in this order; the file keeps it and a reopen runs it.
        let rows = session.queuedTurnIDs.compactMap { id in session.project.agentThread?.turns.first { $0.id == id } }
        let restored = AgentTurns.replacingQueuedRows(AgentTurns.recoveringAfterRelaunch(session.project, keeping: []), with: rows,
                                                      thread: session.project.agentThread)
        let reopenedProject = try ProjectJSON.decode(ProjectJSON.encode(restored))
        #expect(reopenedProject.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == order)
        await check.open()
        await r2.open()
        await running.value
        await parallel.value
        _ = await queued.value
        await session.waitUntilIdle()

        let b = ScriptedConnector(script: Array(repeating: reply, count: 3))
        let reopened = try AgentChatSession(project: reopenedProject, shared: SharedResources.locate(), connector: b, model: "fixture")
        #expect(texts(reopened.queuedTurnIDs, in: reopened.project) == order)
        #expect(reopened.resumeQueued() == nil)
        await reopened.waitUntilIdle()
        let sent = await b.requests.map(Self.message)
        #expect(sent.map { message in order.first { message.contains("\"\($0)\"") } ?? message } == order)
    }

    /// The texts of `texts` the connector was sent, in the order it was sent them.
    private func sentTexts(_ connector: ScriptedConnector, _ texts: [String]) async -> [String] {
        await connector.requests.map(Self.message).compactMap { message in texts.first { message.contains("\"\($0)\"") } }
    }

    private func queuedRowTexts(_ project: Project) -> [String] {
        (project.agentThread?.turns ?? []).filter { $0.state == .queued }.map(\.request.text)
    }

    private func waitingTexts(_ session: AgentChatSession) -> [String] {
        session.queuedTurnIDs.compactMap { id in session.project.agentThread?.turns.first { $0.id == id }?.request.text }
    }

    /// r20 Z3 (X4): two conversion waves wait for the same clip in the order their steers were accepted. S1 steers the Clip 1
    /// run and S2 the Clip 2 run, both aimed at Clip 3, where a long run then starts. Clip 2 ends first, then Clip 1: the
    /// queue, the saved file and the runs after Clip 3 frees all go S1, S2.
    @Test(.timeLimit(.minutes(5))) func twoConversionWavesWaitInTheOrderTheirSteersWereAccepted() async throws {
        let r1 = Gate(), r2 = Gate(), r3 = Gate()
        let steers = ["Add the title", "Change that title to blue"]
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            let text = Self.message(request)
            if text.contains("Tighten clip one") { await r1.wait() }
            if text.contains("Tighten clip two") { await r2.wait() }
            if text.contains("Rework clip three") { await r3.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 5))
        // One step each, so a run ends without taking its steers.
        let (session, clips) = try session(connector, stepBudget: 1)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await connector.requests.count == 1 }
        #expect(await session.steer(.init(text: steers[0], aim: .clip(clips.clip3))) == nil)
        let two = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("R2") { await connector.requests.count == 2 }
        #expect(await session.steer(.init(text: steers[1], aim: .clip(clips.clip3))) == nil)
        let three = Task { await session.send(.init(text: "Rework clip three", aim: .clip(clips.clip3))) }
        try await waitUntil("R3") { await connector.requests.count == 3 }
        await r2.open()
        try await waitUntil("S2 converted") { session.queuedTurnIDs.count == 1 }
        await r1.open()
        try await waitUntil("S1 converted") { session.queuedTurnIDs.count == 2 }
        #expect(waitingTexts(session) == steers)
        #expect(queuedRowTexts(try ProjectJSON.decode(ProjectJSON.encode(session.project))) == steers)
        await r3.open()
        await one.value
        await two.value
        await three.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, steers) == steers)
    }

    /// Holds the next connector check once armed, and says when it is held.
    private actor CheckHold {
        private var armed = false
        let release = Gate()
        let held: AsyncStream<Void>
        private let signal: AsyncStream<Void>.Continuation
        init() {
            let stream = AsyncStream<Void>.makeStream()
            held = stream.stream
            signal = stream.continuation
        }
        func arm() { armed = true }
        func check() async -> ConnectorStatus {
            if armed {
                armed = false
                signal.yield(())
                await release.wait()
            }
            return .ready
        }
    }

    /// r20 Z3 (X5, Y3): a check Stop catches and a converted steer wait in acceptance order, live, in the saved file and
    /// after a reopen. With `steerFirst`, the steer S (aimed at Clip 2, taken by the Clip 1 run) is accepted before B, the
    /// Clip 2 request promoted into its check (X5); otherwise that request is accepted first (Y3). With `reverting`, File ›
    /// Revert reloads the saved file while the check is out. Stop catches the check; Run on, and a save, reopen and Run on,
    /// send the same order.
    @Test(.timeLimit(.minutes(5)), arguments: [(true, false), (false, false), (true, true), (false, true)])
    func aCaughtCheckAndAConvertedSteerKeepOneOrderThroughStopAndReopen(steerFirst: Bool, reverting: Bool) async throws {
        let r1 = Gate(), r2 = Gate()
        let steer = "Keep the music low", waiting = "Then trim the ending"
        let order = steerFirst ? [steer, waiting] : [waiting, steer]
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            let text = Self.message(request)
            if text.contains("Tighten clip one") { await r1.wait() }
            if text.contains("Tighten clip two") { await r2.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let hold = CheckHold()
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6), availability: { await hold.check() })
        let (session, clips) = try session(connector, stepBudget: 1)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await connector.requests.count == 1 }
        // The steer aims at Clip 2 before anything runs there, so the Clip 1 run takes it.
        if steerFirst { #expect(await session.steer(.init(text: steer, aim: .clip(clips.clip2))) == nil) }
        let two = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("R2") { await connector.requests.count == 2 }
        let queued = Task { await session.send(.init(text: waiting, aim: .clip(clips.clip2))) }
        try await waitUntil("queued") { session.queuedRequests.count == 1 }
        // Clip 2's run ends; the waiting request is promoted into a check that stays out.
        await hold.arm()
        await r2.open()
        for await _ in hold.held { break }
        // Without a run on Clip 2, a steer goes to the Clip 1 run (Y3: accepted after the check's request).
        if !steerFirst { #expect(await session.steer(.init(text: steer, aim: .clip(clips.clip2))) == nil) }
        await r1.open()
        try await waitUntil("steer converted") {
            session.project.agentThread?.turns.contains { $0.request.text == steer && $0.state == .queued } == true
        }
        #expect(waitingTexts(session) == order)
        if reverting {
            session.reloadProject(try ProjectJSON.decode(ProjectJSON.encode(session.project)))
            #expect(waitingTexts(session) == order)
        }
        session.stop()
        await hold.release.open()
        await one.value
        await two.value
        _ = await queued.value
        await session.waitUntilIdle()
        #expect(waitingTexts(session) == order)
        // The saved file as it is, with no Undo rewriting its rows first.
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved) == order)
        let sentBefore = await connector.requests.count
        #expect(session.resumeQueued() == nil)
        try await waitUntil("Run on") { await connector.requests.count == sentBefore + 2 }
        await session.waitUntilIdle()
        #expect(Array(await sentTexts(connector, order).suffix(2)) == order)

        let again = ScriptedConnector(script: Array(repeating: reply, count: 3))
        let reopened = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: again, model: "fixture")
        #expect(waitingTexts(reopened) == order)
        #expect(reopened.resumeQueued() == nil)
        await reopened.waitUntilIdle()
        #expect(await sentTexts(again, order) == order)
    }

    /// r21 A7 (GATE2): a steer goes to the run working on its clip now. Run A, admitted on Clip 1, is steered to Clip 2 and
    /// that steer goes out; run B then works on Clip 3. A steer on Clip 2 reaches A's next request, not B.
    @Test(.timeLimit(.minutes(5))) func aSteerReachesTheRunWorkingOnItsClipNow() async throws {
        let a1 = Gate(), a2 = Gate(), b = Gate()
        let calls = Count()
        let reading: JSONValue = .object([
            "say": .string("Reading the clips."), "done": .bool(false),
            "calls": .array([.object(["tool": .string("read_clips"), "args": .object([:])])]),
        ])
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Rework clip three") {
                await b.wait()
                return .init(object: done, model: model, stop: .complete)
            }
            switch await calls.next() {
            case 1: await a1.wait(); return .init(object: reading, model: model, stop: .complete)
            case 2: await a2.wait(); return .init(object: reading, model: model, stop: .complete)
            default: return .init(object: done, model: model, stop: .complete)
            }
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6))
        let (session, clips) = try session(connector)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("A step 1") { await connector.requests.count == 1 }
        #expect(await session.steer(.init(text: "Move to clip two", aim: .clip(clips.clip2))) == nil)
        await a1.open()
        try await waitUntil("A step 2") { await connector.requests.count == 2 }
        #expect(session.runningTurns.map(\.scope) == [.clip(clips.clip2)])
        let three = Task { await session.send(.init(text: "Rework clip three", aim: .clip(clips.clip3))) }
        try await waitUntil("B") { await connector.requests.count == 3 }
        #expect(await session.steer(.init(text: "Add the title", aim: .clip(clips.clip2))) == nil)
        await a2.open()
        await b.open()
        await one.value
        await three.value
        await session.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.contains { $0.instruction.contains("Add the title") && Self.message($0).contains("Tighten clip one") })
        #expect(!requests.contains { Self.message($0).contains("Add the title") })
    }

    /// r21 A3 (AA4): a running answer keeps its question answered, even across Undo. Clip 1's question is answered; a steer
    /// moves the answer to Clip 2 and goes out, then a sync drops the answer's row (as an Undo restore does) while step 2 is
    /// out. The question reads open again, but the answer still runs: a message typed on Clip 1 waits as an ordinary message,
    /// and nothing else goes out until the answer's step ends.
    @Test(.timeLimit(.minutes(5))) func aRunningAnswerKeepsItsQuestionAnsweredAfterASteerAndARestore() async throws {
        let a1 = Gate(), a2 = Gate()
        let calls = Count()
        let (asking, reading, done) = (Self.asking, Self.reading, Self.done)
        let reply: ScriptedConnector.Reply = { _, model in
            switch await calls.next() {
            case 1: return .init(object: asking, model: model, stop: .complete)
            case 2: await a1.wait(); return .init(object: reading, model: model, stop: .complete)
            case 3: await a2.wait(); return .init(object: done, model: model, stop: .complete)
            default: return .init(object: done, model: model, stop: .complete)
            }
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6))
        let (session, clips) = try session(connector)
        await session.send(.init(text: "Pick the tone", aim: .clip(clips.clip1)))
        let card = try #require(session.openQuestions.first)
        let snapshot = session.project
        let answering = Task { await session.send(.init(text: "Crisp", aim: .clip(clips.clip1)), answering: card.turn) }
        try await waitUntil("answer step 1") { await connector.requests.count == 2 }
        #expect(await session.steer(.init(text: "Move to clip two", aim: .clip(clips.clip2))) == nil)
        await a1.open()
        try await waitUntil("answer step 2") { await connector.requests.count == 3 }
        session.updateProject(snapshot)
        #expect(session.openQuestions.map(\.turn) == [card.turn])
        #expect(session.answeringScope(for: card.turn) == .clip(clips.clip2))
        let typed = Task { await session.send(.init(text: "Make it warmer.", aim: .clip(clips.clip1))) }
        // The answer has moved to Clip 2, so Clip 1 is free: the new message goes out, and it is not another answer.
        try await waitUntil("typed sent") { await connector.requests.count == 4 }
        #expect(!session.isAnswerWaiting(for: card.turn))
        #expect(session.queuedTurnIDs.isEmpty)
        await a2.open()
        await answering.value
        await typed.value
        await session.waitUntilIdle()
        #expect(session.answeringScope(for: card.turn) == nil)
        let requests = await connector.requests
        #expect(requests.count == 4)
        #expect(requests.last?.instruction.contains("Make it warmer.") == true)
        #expect(requests.last?.instruction.contains("You asked:") == false)
    }

    /// r21 A1 (AA2, BB2): a check that passes without Stop still starts in acceptance order. With `steerFirst`, the steer S
    /// (taken by the Clip 1 run) was accepted before B, the Clip 2 request whose check is out when S converts: B's check
    /// passes, B yields, and S goes first. Otherwise B was accepted first and goes first. Either way the agent gets them in
    /// the order a file saved while the check was out says.
    @Test(.timeLimit(.minutes(5)), arguments: [true, false])
    func aPassedCheckStartsInTheSavedOrder(steerFirst: Bool) async throws {
        let r1 = Gate(), r2 = Gate()
        let steer = "Keep the music low", waiting = "Then trim the ending"
        let order = steerFirst ? [steer, waiting] : [waiting, steer]
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            let text = Self.message(request)
            if text.contains("Tighten clip one") { await r1.wait() }
            if text.contains("Tighten clip two") { await r2.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let hold = CheckHold()
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6), availability: { await hold.check() })
        let (session, clips) = try session(connector, stepBudget: 1)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await connector.requests.count == 1 }
        if steerFirst { #expect(await session.steer(.init(text: steer, aim: .clip(clips.clip2))) == nil) }
        let two = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("R2") { await connector.requests.count == 2 }
        let queued = Task { await session.send(.init(text: waiting, aim: .clip(clips.clip2))) }
        try await waitUntil("queued") { session.queuedRequests.count == 1 }
        await hold.arm()
        await r2.open()
        for await _ in hold.held { break }
        if !steerFirst { #expect(await session.steer(.init(text: steer, aim: .clip(clips.clip2))) == nil) }
        await r1.open()
        try await waitUntil("steer converted") {
            session.project.agentThread?.turns.contains { $0.request.text == steer && $0.state == .queued } == true
        }
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved) == order)
        #expect(waitingTexts(session) == order)
        await hold.release.open()
        await one.value
        await two.value
        _ = await queued.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, order) == order)
    }

    /// r22 B1 (CC1, YIELD1): B starts its check at once on a free Clip 2, so it has no saved row, and C waits behind it. While B
    /// checks, the Clip 1 run ends and converts the earlier steer S on Clip 2. B passes, yields to S and is saved as it goes
    /// back, before C: the file, the waiting rows and a reopen all say S, B, C. With `full`, the chat can't hold B's row, so B
    /// comes back with the chat-full reason instead of waiting in memory only, and is never sent.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func aYieldedRequestIsSavedBeforeTheNextOne(full: Bool) async throws {
        let r1 = Gate(), bCheck = Gate(), sCheck = Gate()
        let checks = Count()
        let steer = "Keep the music low", direct = "Tighten clip two", follower = "Then trim the ending"
        let all = [steer, direct, follower]
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten clip one") { await r1.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        // Check 2 is B's, check 3 is S's once B has yielded.
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 8), availability: {
            switch await checks.next() {
            case 2: await bCheck.wait()
            case 3: await sCheck.wait()
            default: break
            }
            return .ready
        })
        let (session, clips) = try session(connector, stepBudget: 1)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await connector.requests.count == 1 }
        #expect(await session.steer(.init(text: steer, aim: .clip(clips.clip2))) == nil)
        let two = Task { await session.send(.init(text: direct, aim: .clip(clips.clip2))) }
        try await waitUntil("B checking") { await checks.value >= 2 }
        let three = Task { await session.send(.init(text: follower, aim: .clip(clips.clip2))) }
        try await waitUntil("C queued") { session.queuedRequests.count == 1 }
        await r1.open()
        try await waitUntil("steer converted") { queuedRowTexts(session.project).contains(steer) }
        #expect(queuedRowTexts(session.project) == [steer, follower])
        if full {
            // The chat fills to 40 bytes under its limit: S and C keep their rows, and B's can't be added.
            var project = session.project
            var thread = try #require(project.agentThread)
            var pad = AgentTurn(id: "pad", createdAt: Date(timeIntervalSince1970: 1), request: .init(text: ""), connector: "claude-code",
                                model: "fixture", summary: "Padded.", state: .pending)
            pad.completedAt = pad.createdAt
            thread.turns.insert(pad, at: 0)
            let size = try AgentThreadWire.size(thread)
            thread.turns[0].request.text = String(repeating: "x", count: AgentThreadWire.maxBytes - 40 - size)
            project.agentThread = thread
            session.updateProject(project)
        }
        await bCheck.open()
        try await waitUntil("S checking") { await checks.value >= 3 }
        let waiting = full ? [steer, follower] : all
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved) == waiting)
        #expect(waitingTexts(session) == waiting)
        if full {
            #expect(session.takeRefusedRequests().map { [$0.request.text, $0.reason] } == [[direct, AgentChatSession.chatFullReason]])
        } else {
            // A reopen of that file sends S, then B, then C.
            let reopened = ScriptedConnector(replies: [done, done, done])
            let again = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: reopened, model: "fixture",
                                             stepBudget: 1)
            #expect(again.resumeQueued() == nil)
            await again.waitUntilIdle()
            #expect(await sentTexts(reopened, all) == all)
        }
        await sCheck.open()
        await one.value
        _ = await two.value
        _ = await three.value
        await session.waitUntilIdle()
        let sent = await sentTexts(connector, all)
        #expect(full ? !sent.contains(direct) : sent == all)
    }

    /// r22 B4 (CC5): a caller's cancellation reaches a request that yielded. A held request S is removed and B is sent from
    /// idle on the same clip, so its caller waits while B checks. A revert brings S back with its earlier number and Run on
    /// releases it. B passes and yields to S; once S is out, B's caller cancels. B leaves with its saved row and comes back in
    /// the quote once, and it isn't sent, even after S finishes.
    @Test(.timeLimit(.minutes(5))) func aCallerCancellationAfterAYieldTakesTheRequestOut() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Saved S", aim: .clip(clips.clip1)),
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        let bCheck = Gate(), s = Gate()
        let checks = Count()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Saved S") { await s.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 4), availability: {
            if await checks.next() == 1 { await bCheck.wait() }
            return .ready
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let original = session.project
        #expect(session.removeQueued(id: try #require(session.queuedRequests.first).id))
        let sending = Task { await session.send(.init(text: "Tighten B", aim: .clip(clips.clip1))) }
        try await waitUntil("B checking") { await checks.value == 1 }
        session.reloadProject(original)
        #expect(session.resumeQueued() == nil)
        await bCheck.open()
        try await waitUntil("S out") { await connector.requests.count == 1 }
        #expect(waitingTexts(session) == ["Tighten B"])
        sending.cancel()
        _ = await sending.value
        // The decision, read while S still holds the clip (r23 C5): B is already out of the queue and the file.
        #expect(waitingTexts(session).isEmpty)
        #expect(!queuedRowTexts(session.project).contains("Tighten B"))
        await s.open()
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, ["Saved S", "Tighten B"]) == ["Saved S"])
        let quoted = session.takeRefusedRequests().filter { $0.request.text == "Tighten B" }
        #expect(quoted.map(\.reason) == [AgentChatSession.stoppedBeforeSentReason])
        #expect(!queuedRowTexts(session.project).contains("Tighten B"))
        #expect(session.queuedRequests.isEmpty)
    }

    /// r22 B6 (CC2): two reverts never give one queued request two rows. V0 is saved, R starts on Clip 1, Q waits behind it and
    /// V1 is saved. A revert to V0 keeps Q, unheld, under its own row ID; Run on; a revert to V1 then finds that same row: one
    /// queued row, one waiting request, and Q is sent once.
    @Test(.timeLimit(.minutes(5))) func twoRevertsNeverGiveAQueuedRequestTwoRows() async throws {
        let r = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten clip one") { await r.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 4))
        let (session, clips) = try session(connector)
        let q = "Then trim the ending"
        let v0 = session.project
        let running = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: q, aim: .clip(clips.clip1))) == nil)
        let v1 = session.project
        let rowID = try #require(session.queuedTurnIDs.first)
        session.reloadProject(v0)
        #expect(session.queuedRequests.map(\.request.text) == [q])
        #expect(session.queuedTurnIDs == [rowID])
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        session.reloadProject(v1)
        #expect(queuedRowTexts(session.project) == [q])
        #expect(session.queuedRequests.map(\.request.text) == [q])
        #expect(session.queuedTurnIDs == [rowID])
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        await r.open()
        await running.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [q]) == [q])
    }

    /// r23 C2 (CANCELIDENTITY1, EE1): the file wins. Version A has Q queued behind R1; Q then runs and version B has it
    /// finished. R2 works on the same clip; a revert to A brings Q back held, Run on releases it behind R2, and a revert to B
    /// finds Q's row finished: Q leaves the queue without a queued row, a send or a quote, and a save and reopen agree.
    /// r24 D6 (GG4): with B at capacity, Q's finished row the oldest of 200, recording R2's live row into B evicts it. Q is
    /// still found as ran, in the file as opened; the history may trim it, but no queue, quote or second send comes back.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func aRevertToAVersionWhereTheRequestRanDropsItFromTheQueue(atCapacity: Bool) async throws {
        let r1 = Gate(), r2 = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            let text = Self.message(request)
            if text.contains("Tighten clip one") { await r1.wait() }
            if text.contains("Shorten clip one") { await r2.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6))
        let (session, clips) = try session(connector)
        let q = "Then trim the ending"
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: q, aim: .clip(clips.clip1))) == nil)
        let versionA = session.project
        let rowID = try #require(session.queuedTurnIDs.first)
        await r1.open()
        await first.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [q]) == [q])
        var versionB = session.project
        #expect(versionB.agentThread?.turns.first { $0.id == rowID }.map { $0.state != .queued } == true)
        if atCapacity { versionB = Self.atCapacity(versionB, oldest: rowID) }

        let second = Task { await session.send(.init(text: "Shorten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R2") { await connector.requests.count == 3 }
        session.reloadProject(versionA)
        #expect(session.queuedTurnIDs == [rowID])
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        session.reloadProject(versionB)
        #expect(session.queuedRequests.isEmpty)
        #expect(queuedRowTexts(session.project).isEmpty)
        #expect(session.project.agentThread?.turns.filter { $0.id == rowID }.count == (atCapacity ? 0 : 1))
        #expect(session.project.agentThread?.turns.first { $0.id == rowID }?.state != .queued)
        await r2.open()
        await second.value
        await session.waitUntilIdle()
        #expect(session.needsResume == false)
        #expect(await sentTexts(connector, [q]) == [q])
        #expect(session.takeRefusedRequests().isEmpty)

        // A save and reopen agree: no queued row, Q's one finished row unless the history trimmed it, and nothing goes out.
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved).isEmpty)
        #expect(saved.agentThread?.turns.filter { $0.id == rowID }.count == (atCapacity ? 0 : 1))
        let reopened = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(reopened.queuedRequests.isEmpty && !reopened.needsResume)
        #expect(await sentTexts(connector, [q]) == [q])
    }

    /// r24 D8 (HH4's Mac twin), asked at the connector gate since r25 E1 (II7): a request goes out only once the editor holds
    /// its running row. R runs and Q waits behind it on the same clip; the editor stops taking rows before Q goes out. Q
    /// never goes out unrecorded: it waits behind Run on with its queued row. Once the editor takes rows again, Run on sends
    /// it once, and a save and reopen send nothing more.
    @Test(.timeLimit(.minutes(5))) func aRequestTheEditorCantRecordRunningWaitsBehindRunOn() async throws {
        final class Editor { var takesRows = true; var asked: [String] = [] }
        let r = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten clip one") { await r.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 4))
        let (session, clips) = try session(connector)
        let editor = Editor()
        session.admitsRunningRow = { id in
            editor.asked.append(id)
            return editor.takesRows
        }
        let q = "Then trim the ending"
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: q, aim: .clip(clips.clip1))) == nil)
        let rowID = try #require(session.queuedTurnIDs.first)
        editor.takesRows = false
        await r.open()
        await first.value
        await session.waitUntilIdle()
        #expect(editor.asked.last == rowID)
        #expect(await sentTexts(connector, [q]).isEmpty)
        #expect(session.queuedTurnIDs == [rowID])
        #expect(session.needsResume)
        #expect(queuedRowTexts(session.project) == [q])
        #expect(session.project.agentThread?.turns.filter { $0.id == rowID }.map(\.state) == [.queued])
        #expect(session.takeRefusedRequests().isEmpty)

        editor.takesRows = true
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [q]) == [q])
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved).isEmpty)
        let reopened = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(reopened.queuedRequests.isEmpty && !reopened.needsResume)
    }

    /// r25 E1 (II7): right before a request goes out, the connector gate itself asks whether the project can be written. An
    /// Undo of Locate while the request is being prepared takes that away: the request never goes out and waits behind Run
    /// on with its queued row, not in the quote. Once the project can be written, Run on sends it once.
    @Test(.timeLimit(.minutes(5))) func theGateHoldsARequestWhoseProjectBecameUnwritableWhileItWasPrepared() async throws {
        final class Editor { var missing = false; var reads = 0; var released = false }
        let done = Self.done
        let connector = ScriptedConnector(script: Array(repeating: { _, model in .init(object: done, model: model, stop: .complete) }, count: 2))
        let (session, clips) = try session(connector)
        let editor = Editor()
        let context = session.context
        session.writeReason = { editor.missing ? "Locate the recording to chat." : nil }
        session.readContext = {
            // The first read places the request as it is accepted; a later one builds it after its admission, and the Undo
            // lands then, before it goes out.
            editor.reads += 1
            if editor.reads >= 2, !editor.released { editor.missing = true }
            return context
        }
        let text = "Tighten clip one"
        #expect(await session.send(.init(text: text, aim: .clip(clips.clip1))) == nil)
        await session.waitUntilIdle()
        #expect(editor.reads >= 2)
        #expect(await connector.requests.isEmpty)
        #expect(queuedRowTexts(session.project) == [text])
        #expect(session.needsResume)
        #expect(session.takeRefusedRequests().isEmpty)

        editor.released = true
        editor.missing = false
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [text]) == [text])
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved).isEmpty)
    }

    /// A finished row of another chat session, for a version built by hand (r25 E7).
    static func finished(_ id: String, _ text: String, aim: AgentAim? = nil) -> AgentTurn {
        var turn = AgentTurn(id: id, createdAt: Date(timeIntervalSince1970: 1_795_000_000), request: .init(text: text, aim: aim),
                             connector: "claude-code", model: "fixture", summary: "Done.", state: .kept)
        turn.completedAt = turn.createdAt
        return turn
    }

    /// r25 E7: the app's turn IDs are `t<N>-<8 hex>`, numbered in order and unique, and a test process keeps plain `t<N>`.
    @Test func theAppsTurnIDsAreNumberedAndUnique() async throws {
        let ids = (1...200).map { AgentTurnIDs.unique.make($0) }
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { $0.wholeMatch(of: /t\d+-[0-9a-f]{8}/) != nil && !AgentTurnIDs.isLegacy($0) })
        #expect(ids.map(AgentTurnIDs.ordinal(of:)) == (1...200).map(Optional.some))
        #expect(AgentTurnIDs.sequential.make(7) == "t7" && AgentTurnIDs.isLegacy("t7") && !AgentTurnIDs.isLegacy("q7"))
        #expect(TestProcess.isRunning)
        let connector = ScriptedConnector(script: [reply(Self.done)])
        let (session, clips) = try session(connector)
        session.turnIDs = .unique
        await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1)))
        await session.waitUntilIdle()
        let id = try #require(session.project.agentThread?.turns.last?.id)
        #expect(id.wholeMatch(of: /t\d+-[0-9a-f]{8}/) != nil)
    }

    /// r25 E7: a request ID names one scheduler entry; a second entry under it is never created.
    @Test func aSecondEntryUnderAnExistingIDIsNeverCreated() {
        var scheduler = AgentChatScheduler(maxConcurrent: 1)
        scheduler.enqueueWithoutScheduling(.init(id: "a", scope: .clip("c1")))
        scheduler.enqueueWithoutScheduling(.init(id: "a", scope: .clip("c2")))
        scheduler.enqueueFrontWithoutScheduling(.init(id: "a", scope: .clip("c3")))
        #expect(scheduler.queued.map(\.id) == ["a"])
        _ = scheduler.schedule()
        scheduler.enqueueWithoutScheduling(.init(id: "a", scope: .clip("c1")))
        #expect(scheduler.queued.isEmpty && scheduler.running.map(\.id) == ["a"])
    }

    /// r25 E7 (II1): numbering restarts after a reopen, so version B, from another chat session, has a finished request
    /// under the number Q later gets in version A. A revert to B while R works keeps Q; Run on; then a revert to A finds the
    /// same Q, not a second copy. With the app's IDs nothing collides. Either way one entry, one row, one send.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func aSecondRevertAfterAnIDCollisionKeepsOneCopyOfTheRequest(unique: Bool) async throws {
        let r = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten clip one") { await r.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6))
        let (session, clips) = try session(connector)
        if unique { session.turnIDs = .unique }
        let q = "Add captions"
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: q, aim: .clip(clips.clip1))) == nil)
        let versionA = session.project
        let rowID = try #require(session.queuedTurnIDs.first)
        var versionB = versionA
        let number = try #require(AgentTurnIDs.ordinal(of: rowID))
        versionB.agentThread?.turns = [Self.finished("t\(number)" + (unique ? "-0badc0de" : ""), "Read the clips")]

        session.reloadProject(versionB)
        #expect(session.queuedRequests.map(\.request.text) == [q])
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        session.reloadProject(versionA)
        #expect(session.queuedRequests.map(\.request.text) == [q])
        #expect(queuedRowTexts(session.project) == [q])
        await r.open()
        await first.value
        await session.waitUntilIdle()
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [q]) == [q])
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved).isEmpty)
        let reopened = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(reopened.queuedRequests.isEmpty && !reopened.needsResume)
    }

    /// r25 E7 (II2): version B has a different request queued under the number Q has. A revert to B keeps both: B's request
    /// under its row, Q under a row of its own, so the bubbles and the file agree, and Run on sends each once.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func twoDifferentQueuedRequestsUnderOneNumberBothStay(unique: Bool) async throws {
        let r = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten clip one") { await r.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6))
        let (session, clips) = try session(connector)
        if unique { session.turnIDs = .unique }
        let q = "Add captions", other = "Read the clips"
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: q, aim: .clip(clips.clip1))) == nil)
        let rowID = try #require(session.queuedTurnIDs.first)
        var versionB = session.project
        let number = try #require(AgentTurnIDs.ordinal(of: rowID))
        var queued = Self.finished("t\(number)" + (unique ? "-0badc0de" : ""), other, aim: .clip(clips.clip2))
        queued.state = .queued
        queued.completedAt = nil
        versionB.agentThread?.turns = [queued]

        session.reloadProject(versionB)
        #expect(Set(session.queuedRequests.map(\.request.text)) == [q, other])
        #expect(Set(queuedRowTexts(session.project)) == [q, other])
        #expect(session.queuedTurnIDs.count == 2 && Set(session.queuedTurnIDs).count == 2)
        let reopened = try AgentChatSession(project: ProjectJSON.decode(ProjectJSON.encode(session.project)),
                                            shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(Set(reopened.queuedRequests.map(\.request.text)) == [q, other])
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        await r.open()
        await first.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [q, other]).sorted() == [other, q].sorted())
    }

    /// r25 E7 (E4, REGRESSIONS1): a delivered steer can move a run's saved aim to another clip. A revert to the version where
    /// the request finished, its row now aimed at Clip 2, still finds it ran: it isn't queued or sent again.
    @Test(.timeLimit(.minutes(5))) func aRequestWhoseRunMovedToAnotherClipStillCountsAsRan() async throws {
        let r1 = Gate(), r2 = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            let text = Self.message(request)
            if text.contains("Tighten clip one") { await r1.wait() }
            if text.contains("Shorten clip one") { await r2.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6))
        let (session, clips) = try session(connector)
        let q = "Then trim the ending"
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: q, aim: .clip(clips.clip1))) == nil)
        let versionA = session.project
        let rowID = try #require(session.queuedTurnIDs.first)
        await r1.open()
        await first.value
        await session.waitUntilIdle()
        var versionB = session.project
        let index = try #require(versionB.agentThread?.turns.firstIndex { $0.id == rowID })
        versionB.agentThread?.turns[index].request.aim = .clip(clips.clip2)

        let second = Task { await session.send(.init(text: "Shorten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R2") { await connector.requests.count == 3 }
        session.reloadProject(versionA)
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        session.reloadProject(versionB)
        #expect(session.queuedRequests.isEmpty)
        #expect(queuedRowTexts(session.project).isEmpty)
        await r2.open()
        await second.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [q]) == [q])
    }

    /// `version` with its thread at the 200-row cap: the row `oldest` first, then plain finished rows that can give way.
    static func atCapacity(_ version: Project, oldest: String) -> Project {
        var version = version
        guard var thread = version.agentThread, let first = thread.turns.first(where: { $0.id == oldest }) else { return version }
        thread.turns = [first] + (1..<AgentThreadWire.maxTurns).map { index in
            var turn = AgentTurn(id: "n\(index)", createdAt: first.createdAt.addingTimeInterval(Double(index)),
                                 request: .init(text: "Note \(index)"), connector: first.connector, model: first.model,
                                 summary: "Noted.", state: .kept)
            turn.completedAt = turn.createdAt
            return turn
        }
        version.agentThread = thread
        return version
    }

    /// r24 D4 (WRITESREVERT2): turn IDs repeat across a document's versions. A version restored while W waits has a different,
    /// finished request under W's row ID; W never ran, so it stays, saved again under a fresh ID, and Run on sends it once.
    /// The other request's row is left as it was.
    @Test(.timeLimit(.minutes(5))) func aRevertToAVersionWithAnotherRequestUnderTheWaitingRowsIDKeepsIt() async throws {
        let r = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten clip one") { await r.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 4))
        let (session, clips) = try session(connector)
        let w = "Add captions"
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: w, aim: .clip(clips.clip1))) == nil)
        let rowID = try #require(session.queuedTurnIDs.first)
        // The other version: the same row ID holds a different request that finished in an earlier chat session.
        var other = session.project
        var thread = try #require(other.agentThread)
        let index = try #require(thread.turns.firstIndex { $0.id == rowID })
        var earlier = AgentTurn(id: rowID, createdAt: thread.turns[index].createdAt.addingTimeInterval(-3_600),
                                request: .init(text: "Read the clips"), connector: "claude-code", model: "fixture",
                                summary: "Read.", state: .kept)
        earlier.completedAt = earlier.createdAt
        thread.turns.remove(at: index)
        thread.turns.insert(earlier, at: thread.turns.firstIndex { $0.state == .queued } ?? thread.turns.endIndex)
        other.agentThread = thread

        session.reloadProject(other)
        #expect(session.queuedRequests.map(\.request.text) == [w])
        let freshID = try #require(session.queuedTurnIDs.first)
        #expect(freshID != rowID)
        #expect(queuedRowTexts(session.project) == [w])
        #expect(session.project.agentThread?.turns.first { $0.id == rowID } == earlier)
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        await r.open()
        await first.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, [w]) == [w])
        #expect(session.takeRefusedRequests().isEmpty)
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(queuedRowTexts(saved).isEmpty)
        let kept = saved.agentThread?.turns.first { $0.id == rowID }
        #expect(kept?.request.text == earlier.request.text && kept?.state == .kept)
    }

    /// r21 A1 (AA3): File › Revert between two conversions keeps the steers in the order they were accepted. S1 (on the
    /// Clip 1 run) and S2 (on the Clip 2 run) both aim at Clip 3, where a long run works. Clip 1 ends and S1 converts; the
    /// file saved then is reverted to; Clip 2 ends and S2 converts. The queue, the file and Run on all go S1, S2.
    @Test(.timeLimit(.minutes(5))) func aRevertBetweenConversionsKeepsTheSteersInAcceptanceOrder() async throws {
        let r1 = Gate(), r2 = Gate(), r3 = Gate()
        let steers = ["Add the title", "Change that title to blue"]
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            let text = Self.message(request)
            if text.contains("Tighten clip one") { await r1.wait() }
            if text.contains("Tighten clip two") { await r2.wait() }
            if text.contains("Rework clip three") { await r3.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 5))
        let (session, clips) = try session(connector, stepBudget: 1)
        let one = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("R1") { await connector.requests.count == 1 }
        #expect(await session.steer(.init(text: steers[0], aim: .clip(clips.clip3))) == nil)
        let two = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("R2") { await connector.requests.count == 2 }
        #expect(await session.steer(.init(text: steers[1], aim: .clip(clips.clip3))) == nil)
        let three = Task { await session.send(.init(text: "Rework clip three", aim: .clip(clips.clip3))) }
        try await waitUntil("R3") { await connector.requests.count == 3 }
        await r1.open()
        try await waitUntil("S1 converted") { session.queuedTurnIDs.count == 1 }
        session.reloadProject(try ProjectJSON.decode(ProjectJSON.encode(session.project)))
        await r2.open()
        try await waitUntil("S2 converted") { session.queuedTurnIDs.count == 2 }
        #expect(waitingTexts(session) == steers)
        #expect(queuedRowTexts(try ProjectJSON.decode(ProjectJSON.encode(session.project))) == steers)
        await r3.open()
        await one.value
        await two.value
        await three.value
        await session.waitUntilIdle()
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, steers) == steers)
    }

    /// r21 A1 (ORDER1): File › Revert while a steer still waits on its run never lets it pass a request on its clip that was
    /// queued before it. Q waits behind the Clip 2 run; S steers that run; the file is reverted to; the run ends without
    /// taking S. Run on sends Q, then S.
    @Test(.timeLimit(.minutes(5))) func aRevertNeverLetsAnAttachedSteerPassAnEarlierRequest() async throws {
        let r2 = Gate()
        let order = ["Then trim the ending", "Keep the music low"]
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten clip two") { await r2.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 4))
        let (session, clips) = try session(connector, stepBudget: 1)
        let running = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(clips.clip2))) }
        try await waitUntil("R") { await connector.requests.count == 1 }
        let queued = Task { await session.send(.init(text: order[0], aim: .clip(clips.clip2))) }
        try await waitUntil("Q queued") { session.queuedRequests.count == 1 }
        #expect(await session.steer(.init(text: order[1], aim: .clip(clips.clip2))) == nil)
        session.reloadProject(try ProjectJSON.decode(ProjectJSON.encode(session.project)))
        await r2.open()
        await running.value
        try await waitUntil("S converted") { session.queuedTurnIDs.count == 2 }
        #expect(waitingTexts(session) == order)
        #expect(queuedRowTexts(try ProjectJSON.decode(ProjectJSON.encode(session.project))) == order)
        #expect(session.resumeQueued() == nil)
        _ = await queued.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, order) == order)
    }

    @MainActor private final class SessionBox { var session: AgentChatSession? }

    /// A save of a queued row tells its observer only after the session knows the row's id, so removing it there deletes the row.
    @Test(.timeLimit(.minutes(5))) func removingAQueuedRequestDuringItsSaveDropsTheSavedRow() async throws {
        let gate = Gate()
        let connector = ScriptedConnector(script: [gated(gate, Self.done), reply(Self.done)])
        let (session, clips) = try session(connector)
        let running = Task { await session.send(.init(text: "Long A", aim: .clip(clips.clip1))) }
        try await waitUntil("A out") { await connector.requests.count == 1 }
        var removed: Bool?
        session.onChange = {
            guard removed == nil, let id = session.queuedRequests.first(where: { $0.request.text == "Queued B" })?.id else { return }
            removed = session.removeQueued(id: id)
        }
        #expect(await session.send(.init(text: "Queued B", aim: .clip(clips.clip1))) == nil)
        #expect(removed == true)
        #expect(session.queuedRequests.isEmpty)
        #expect(!queuedRowTexts(session.project).contains("Queued B"))
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let reopened = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(reopened.queuedRequests.isEmpty)
        #expect(!queuedRowTexts(reopened.project).contains("Queued B"))
        await gate.open()
        await running.value
        await session.waitUntilIdle()
    }

    /// A request that yields back into the queue is saved before the observer runs, so removing it there deletes the row.
    @Test(.timeLimit(.minutes(5))) func removingAYieldedRequestDuringItsSaveDropsTheSavedRow() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Saved S", aim: .clip(clips.clip1)),
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        let bCheck = Gate(), s = Gate()
        let checks = Count()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Saved S") { await s.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 4), availability: {
            if await checks.next() == 1 { await bCheck.wait() }
            return .ready
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let original = session.project
        #expect(session.removeQueued(id: try #require(session.queuedRequests.first).id))
        var removed: Bool?
        session.onChange = {
            guard removed == nil, let id = session.queuedRequests.first(where: { $0.request.text == "Tighten B" })?.id else { return }
            removed = session.removeQueued(id: id)
        }
        let sending = Task { await session.send(.init(text: "Tighten B", aim: .clip(clips.clip1))) }
        try await waitUntil("B checking") { await checks.value == 1 }
        session.reloadProject(original)
        #expect(session.resumeQueued() == nil)
        await bCheck.open()
        try await waitUntil("S out") { await connector.requests.count == 1 }
        #expect(removed == true)
        #expect(!queuedRowTexts(session.project).contains("Tighten B"))
        await s.open()
        _ = await sending.value
        await session.waitUntilIdle()
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let reopened = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(reopened.queuedRequests.isEmpty)
        #expect(!queuedRowTexts(reopened.project).contains("Tighten B"))
    }

    /// A Continue held behind the last queued row does not leave Run on when a reload drops that row.
    @Test(.timeLimit(.minutes(5))) func aReloadWithoutTheLastQueuedRowDropsTheHeldContinue() async throws {
        let first = Gate()
        let connector = ScriptedConnector(script: [gated(first, Self.reading), reply(Self.done)])
        let (session, clips) = try session(connector, stepBudget: 1)
        let tighten = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("the first request") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: "Then trim the ending", aim: .clip(clips.clip1))) == nil)
        session.writeReason = { "Missing" }
        await first.open()
        await tighten.value
        try await waitUntil("the hold") { session.needsResume && !session.isBusy }
        var stopped = session.project
        stopped.agentThread?.turns.removeAll { $0.state == .queued }
        #expect(stopped.agentThread?.turns.contains { $0.request.text == "Tighten clip one" && $0.state == .stopped } == true)
        session.writeReason = nil
        await session.resume()
        #expect(session.queuedRequests.contains { $0.request.text == "Tighten clip one" })
        session.reloadProject(stopped)
        #expect(!session.needsResume)
        #expect(session.queuedRequests.isEmpty)
        #expect(session.project.agentThread?.turns.contains { $0.request.text == "Tighten clip one" && $0.state == .stopped } == true)
    }

    /// A quoted refusal of a legacy row stays when a reload brings that id back for a different request, and goes when it is the same one.
    @Test(.timeLimit(.minutes(5))) func aReloadDropsARefusedRowOnlyWhenTheProjectAndRequestMatch() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let row = AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000),
                            request: .init(text: "Request A", aim: .clip(clips.clip1)),
                            connector: "claude-code", model: "fixture", state: .queued)
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [row])
        let connector = ScriptedConnector(script: [reply(Self.done)], availability: {
            .unavailable(reason: "Claude Code isn't running.")
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        var other = project
        other.agentThread?.turns = [AgentTurn(id: "t1", createdAt: row.createdAt, request: .init(text: "Request B", aim: .clip(clips.clip1)),
                                              connector: "claude-code", model: "fixture", state: .queued)]
        session.reloadProject(other)
        let kept = session.takeRefusedRequests()
        #expect(kept.map(\.request.text) == ["Request A"])
        #expect(kept.first?.sourceProjectID == project.id)

        let again = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        #expect(again.resumeQueued() == nil)
        await again.waitUntilIdle()
        again.reloadProject(project)
        #expect(again.takeRefusedRequests().isEmpty)
    }

    /// Cancelling a whole-project request that yielded to another clip's earlier request takes it out before that clip finishes.
    @Test(.timeLimit(.minutes(5))) func aCallerCancellationAfterAYieldOnAnotherScopeTakesTheRequestOut() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Saved S", aim: .clip(clips.clip1)),
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        let bCheck = Gate(), s = Gate()
        let checks = Count()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Saved S") { await s.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 4), availability: {
            if await checks.next() == 1 { await bCheck.wait() }
            return .ready
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let original = session.project
        #expect(session.removeQueued(id: try #require(session.queuedRequests.first).id))
        final class Flag: @unchecked Sendable { var value = false }
        let returned = Flag()
        let sending = Task { @MainActor in
            await session.send(.init(text: "Tighten B", aim: .clip(nil)))
            returned.value = true
        }
        try await waitUntil("B checking") { await checks.value == 1 }
        session.reloadProject(original)
        #expect(session.resumeQueued() == nil)
        await bCheck.open()
        try await waitUntil("S out") { await connector.requests.count == 1 }
        await Task.yield()
        #expect(returned.value == false)
        sending.cancel()
        await s.open()
        _ = await sending.value
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, ["Saved S", "Tighten B"]) == ["Saved S"])
        #expect(session.takeRefusedRequests().filter { $0.request.text == "Tighten B" }.map(\.reason) == [AgentChatSession.stoppedBeforeSentReason])
        #expect(session.queuedRequests.isEmpty)
        #expect(!queuedRowTexts(session.project).contains("Tighten B"))
    }

    /// Three reverts between a legacy id and the fresh id a request was saved under keep one copy, sent once.
    @Test(.timeLimit(.minutes(5))) func threeRevertsBetweenALegacyIdAndItsFreshIdSendTheRequestOnce() async throws {
        let hold = Gate()
        let done = Self.done
        let reply: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Long run") { await hold.wait() }
            return .init(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: reply, count: 6))
        let (session, clips) = try session(connector)
        let running = Task { await session.send(.init(text: "Long run", aim: .clip(clips.clip1))) }
        try await waitUntil("L") { await connector.requests.count == 1 }
        #expect(await session.send(.init(text: "Trim A", aim: .clip(clips.clip1))) == nil)
        let versionA = session.project
        let legacy = try #require(session.queuedTurnIDs.first)
        #expect(AgentTurnIDs.isLegacy(legacy))
        var versionB = versionA
        versionB.agentThread?.turns = (versionA.agentThread?.turns ?? []).map { turn in
            guard turn.id == legacy, turn.state == .queued else { return turn }
            return AgentTurn(id: turn.id, createdAt: turn.createdAt, request: .init(text: "Trim B", aim: turn.request.aim),
                             connector: turn.connector, model: turn.model, state: .queued)
        }
        session.reloadProject(versionB)
        let fresh = try #require(session.project.agentThread?.turns.first { $0.state == .queued && $0.request.text == "Trim A" }?.id)
        #expect(fresh != legacy)
        let saved = session.project
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        session.reloadProject(versionA)
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        session.reloadProject(saved)
        #expect(session.queuedRequests.filter { $0.request.text == "Trim A" }.count == 1)
        await hold.open()
        await running.value
        await session.waitUntilIdle()
        if session.needsResume { #expect(session.resumeQueued() == nil) }
        await session.waitUntilIdle()
        #expect(await sentTexts(connector, ["Trim A"]) == ["Trim A"])
        #expect(session.queuedRequests.filter { $0.request.text == "Trim A" }.isEmpty)
    }

    enum CancelOrder: String, CaseIterable, Sendable { case stopThenCancel, cancelThenStop, cancelStopResume }

    /// A caller's cancellation during the check wins over Stop, in either order, so the request is quoted and Run on sends nothing.
    @Test(.timeLimit(.minutes(5)), arguments: CancelOrder.allCases)
    func aCallerCancellationDuringPreflightBeatsStop(_ order: CancelOrder) async throws {
        let entered = Gate(), release = Gate(), saw = Gate()
        let connector = ScriptedConnector(script: [reply(Self.done)], availability: {
            await entered.open()
            while await release.opened == false {
                if Task.isCancelled {
                    await saw.open()
                    break
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            if await release.opened == false { await release.wait() }
            return .ready
        })
        let (session, clips) = try session(connector)
        let sending = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) }
        try await waitUntil("checking") { await entered.opened }
        switch order {
        case .stopThenCancel:
            session.stop()
            sending.cancel()
            try await Task.sleep(for: .milliseconds(50))
        case .cancelThenStop:
            sending.cancel()
            try await waitUntil("caller cancel") { await saw.opened }
            session.stop()
        case .cancelStopResume:
            sending.cancel()
            try await waitUntil("caller cancel") { await saw.opened }
            session.stop()
            _ = session.resumeQueued()
        }
        await release.open()
        _ = await sending.value
        await session.waitUntilIdle()
        #expect(!session.needsResume)
        #expect(session.queuedRequests.isEmpty)
        #expect(!queuedRowTexts(session.project).contains("Tighten clip one"))
        #expect(session.takeRefusedRequests().map { [$0.request.text, $0.reason] } == [["Tighten clip one", AgentChatSession.stoppedBeforeSentReason]])
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await connector.requests.isEmpty)
    }

    /// KK10: a write hold that lands before the first send, including while picture support is checked, requeues the row
    /// and never publishes it stopped.
    @Test(.timeLimit(.minutes(5))) func aWriteHoldDuringPicturePreparationNeverPublishesStopped() async throws {
        let hold = Gate(), entered = Count()
        let done = Self.done
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: done, model: model, stop: .complete) }])
        await connector.setImageSupport(true)
        await connector.setBeforeImages {
            _ = await entered.next()
            await hold.wait()
        }
        let (session, clips) = try session(connector)
        defer { session.close(); Task { await hold.open() } }
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let aim = AgentAim.mark(clips.clip1, seconds: 1, shape: shape, project: session.project)
            ?? AgentAim.mark(clips.clip1, seconds: 1, shape: shape)
        var sawStopped = false
        var paused = false
        session.onChange = {
            let turn = session.project.agentThread?.turns.first { $0.request.text == "Brighten this" }
            if turn?.state == .running, !paused {
                paused = true
                _ = session.pauseForUnwritable()
            }
            if turn?.state == .stopped { sawStopped = true }
        }
        let sending = Task { await session.send(.init(text: "Brighten this", aim: aim)) }
        try await waitUntil("the run is held") {
            if paused { return true }
            return await entered.value > 0
        }
        if !paused { _ = session.pauseForUnwritable() }
        await hold.open()
        _ = await sending.value
        await session.waitUntilIdle()
        #expect(!sawStopped)
        #expect(session.project.agentThread?.turns.contains { $0.request.text == "Brighten this" && $0.state == .queued } == true)
        #expect(await connector.requests.isEmpty)
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 1)
    }

    #if DEBUG
    /// REGRESSIONS1: an answer admitted, then held before it goes out, still carries its question when Run on sends it.
    @Test(.timeLimit(.minutes(5))) func aHeldAnswerKeepsItsQuestion() async throws {
        let connector = ScriptedConnector(replies: [Self.asking, Self.done, Self.done])
        let (session, clips) = try session(connector)
        defer { session.close() }
        #expect(await session.send(.init(text: "Tighten the opening.", aim: .clip(clips.clip1))) == nil)
        await session.waitUntilIdle()
        let card = try #require(session.openQuestions.first)
        session.preparingRequest = { session.writeReason = { "Missing" } }
        #expect(await session.send(.init(text: "Crisp", aim: .clip(clips.clip1)), answering: card.turn) == nil)
        session.preparingRequest = nil
        #expect(await connector.requests.count == 1)
        session.writeReason = nil
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        let sent = try #require(await connector.requests.last?.instruction)
        #expect(sent.contains("You asked: “Pick a tone” My answer: Crisp"))
        #expect(session.openQuestions.isEmpty)
    }

    /// REGRESSIONS1: a queued row's bought receipt and offer survive admit-then-hold.
    @Test(.timeLimit(.minutes(5))) func aHeldQueuedRowKeepsItsReceiptAndOffer() async throws {
        let clips = try FixtureLoader.decode(Clips.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(clips.project))
        let when = Date(timeIntervalSince1970: 1_795_790_000)
        let receipt = AgentTurn.Event(kind: .bought, undoName: "Score $2.00", target: "Score", at: when)
        let offer = AgentTurn.Offer(id: "offer-score", kind: .generateMusic, label: "Score", quoteUSD: "2.00")
        let queued = AgentTurn(id: "q-bought", createdAt: when, request: .init(text: "Keep the invented score.", aim: .clip(clips.clip1)),
                               connector: "claude-code", model: "fixture", state: .queued, offers: [offer], events: [receipt])
        project.agentThread = AgentThread(id: "loaded", turns: [queued])
        let connector = ScriptedConnector(replies: [Self.done])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        defer { session.close() }
        let spent = AgentTurns.spentUSD(in: project)
        session.preparingRequest = { session.writeReason = { "Missing" } }
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        session.preparingRequest = nil
        session.writeReason = nil
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == "Keep the invented score." })
        #expect(row.state == .queued)
        #expect(row.events.contains(receipt))
        #expect(row.offers == [offer])
        #expect(AgentTurns.spentUSD(in: session.project) == spent)
    }
    #endif

    /// ACCEPTANCE2: a resume the editor rejects never publishes a running row, and one it accepts then sends.
    @Test(.timeLimit(.minutes(5))) func aRejectedResumeNeverPublishesRunning() async throws {
        let steps = Count()
        let reading = Self.reading
        let done = Self.done
        let connector = ScriptedConnector(script: [{ _, model in
            let object = await steps.next() == 1 ? reading : done
            return RawCompletion(object: object, model: model, stop: .complete)
        }, { _, model in RawCompletion(object: done, model: model, stop: .complete) }])
        let (session, clips) = try session(connector, stepBudget: 1)
        defer { session.close() }
        #expect(await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) == nil)
        await session.waitUntilIdle()
        let turnID = try #require(session.project.agentThread?.turns.first { $0.request.text == "Tighten clip one" }?.id)
        var sawRunning = false
        session.onChange = {
            if session.project.agentThread?.turns.contains(where: { $0.id == turnID && $0.state == .running }) == true {
                sawRunning = true
            }
        }
        session.acceptResume = { candidate in
            if session.project.agentThread?.turns.contains(where: { $0.id == turnID && $0.state == .running }) == true {
                sawRunning = true
            }
            _ = candidate
            return nil
        }
        await session.resume()
        await session.waitUntilIdle()
        #expect(!sawRunning)
        #expect(session.project.agentThread?.turns.first { $0.id == turnID }?.state != .running)
        #expect(session.liveTurnIDs(in: .resumable) == [turnID])
        session.acceptResume = { $0 }
        await session.resume()
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 2)
        #expect(session.project.agentThread?.turns.first { $0.id == turnID }?.state != .running)
    }

    #if DEBUG
    /// ACCEPTANCE2: the connector gate treats a stopped row with the same aim as a write hold, and sends nothing.
    @Test(.timeLimit(.minutes(5))) func aStoppedRowWithTheSameAimIsHeldInsteadOfSent() async throws {
        let connector = ScriptedConnector(replies: [Self.done])
        let (session, clips) = try session(connector)
        defer { session.close() }
        session.preparingRequest = {
            var project = session.project
            guard var thread = project.agentThread, let index = thread.turns.firstIndex(where: { $0.state == .running }) else { return }
            thread.turns[index].state = .stopped
            project.agentThread = thread
            session.updateProject(project)
        }
        #expect(await session.send(.init(text: "Tighten clip one", aim: .clip(clips.clip1))) == nil)
        await session.waitUntilIdle()
        #expect(await connector.requests.isEmpty)
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == "Tighten clip one" })
        #expect(row.state == .queued)
    }
    #endif

    /// The message a request carries, read from its instruction.
    private nonisolated static func message(_ request: LLMRequest) -> String {
        let marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n"
        guard let range = request.instruction.range(of: marker) else { return request.instruction }
        return String(request.instruction[range.upperBound...].prefix { $0 != "\n" })
    }
}
