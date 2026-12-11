import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct AgentChatParallelReplayTests {
    private struct ParallelFixture: Decodable {
        struct TwoClips: Decodable {
            let clip1Request: String
            let clip2Request: String
            let clip1Proposal: JSONValue
            let clip2Proposal: JSONValue
            let clip1Say: String
            let clip2Say: String
        }
        struct CrossClip: Decodable {
            let clip1Request: String
            let clip2Request: String
            let badProposal: JSONValue
            let expectedRefusal: String
            let fixedProposal: JSONValue
            let clip2Proposal: JSONValue
        }
        struct SpendRequest: Decodable {
            let clipId: String
            let text: String
            let quoteUSD: String
            let say: String
        }
        struct SpendHold: Decodable {
            let capUSD: String
            let requests: [SpendRequest]
            let expectedShortfallUSD: String
        }
        struct OverlapUndo: Decodable {
            let clip1Proposal: JSONValue
            let clip2Proposal: JSONValue
            let clip1CutWordId: String
            let clip2CutWordId: String
            let expectedRequiresConfirmation: Bool
            let expectedKeptCutWordIdsAfterUndoClip1: [String]
        }
        struct RevisionSharedWordRefusal: Decodable {
            let clip2StartWordId: String
            let sharedWordId: String
            let soloRequest: String
            let soloProposal: JSONValue
            let revisionRequest: String
            let revisionProposal: JSONValue
            let clip2Request: String
            let clip2Proposal: JSONValue
            let expectedRefusal: String
        }
        let project: String
        let clip1: String
        let clip2: String
        let clip3: String
        let clip4: String
        let twoClips: TwoClips
        let crossClipRefusal: CrossClip
        let spendHoldAtCap: SpendHold
        let overlapUndo: OverlapUndo
        let revisionSharedWordRefusal: RevisionSharedWordRefusal
    }

    private struct SkillQuestionFixture: Decodable {
        let project: String
        let clip1: String
        let clip2: String
        let firstMessage: String
        let firstQuestion: JSONValue
        let firstAnswer: String
        let firstFinish: String
        let followUpMessage: String
        let followUpQuestion: JSONValue
        let followUpAnswer: String
        let followUpFinish: String
        let otherClipMessage: String
        let otherClipFinish: String
        let skillName: String
        let skillMessage: String
        let skillFinish: String
    }

    private final class AsyncGate: Sendable {
        struct State: Sendable {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }
        private let state = Mutex(State())

        func wait() async {
            await withCheckedContinuation { continuation in
                let shouldResume = state.withLock { s -> Bool in
                    if s.opened { return true }
                    s.waiters.append(continuation)
                    return false
                }
                if shouldResume { continuation.resume() }
            }
        }

        func open() {
            let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.opened = true
                let list = s.waiters
                s.waiters.removeAll()
                return list
            }
            for waiter in waiters { waiter.resume() }
        }
    }

    private final class BarrierState: Sendable {
        struct Values: Sendable {
            var active = 0
            var maxActive = 0
            var activePerClip: [String: Int] = [:]
            var maxPerClip: [String: Int] = [:]
            var entered: [String] = []
        }
        let values = Mutex(Values())

        func enter(_ key: String) -> Int {
            values.withLock { state in
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                let per = state.activePerClip[key, default: 0] + 1
                state.activePerClip[key] = per
                state.maxPerClip[key] = max(state.maxPerClip[key, default: 0], per)
                state.entered.append(key)
                return state.active
            }
        }

        func leave(_ key: String) {
            values.withLock { state in
                state.active = max(0, state.active - 1)
                state.activePerClip[key] = max(0, state.activePerClip[key, default: 1] - 1)
            }
        }
    }

    private func reply(_ say: String, done: Bool = true, calls: [JSONValue] = [], question: JSONValue? = nil) -> JSONValue {
        var obj: [String: JSONValue] = ["say": .string(say), "calls": .array(calls), "done": .bool(done)]
        if let question { obj["question"] = question }
        return .object(obj)
    }

    private nonisolated static func currentMessage(in instruction: String) -> String {
        let marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n"
        guard let range = instruction.range(of: marker) else { return instruction }
        let tail = instruction[range.upperBound...]
        return String(tail.prefix { $0 != "\n" })
    }

    private func usd(_ text: String) -> Decimal {
        Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    @Test func twoClipsRunConcurrentlyWithIndependentRowsAndUndo() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let barrier = BarrierState()
        let bothIn = AsyncGate()
        let release = AsyncGate()

        let clip1Reply = reply(fixture.twoClips.clip1Say, calls: [fixture.twoClips.clip1Proposal])
        let clip2Reply = reply(fixture.twoClips.clip2Say, calls: [fixture.twoClips.clip2Proposal])

        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                let isClip1 = Self.currentMessage(in: request.instruction).contains(fixture.twoClips.clip1Request)
                let key = isClip1 ? fixture.clip1 : fixture.clip2
                if barrier.enter(key) == 2 { bothIn.open() }
                await release.wait()
                barrier.leave(key)
                return RawCompletion(object: isClip1 ? clip1Reply : clip2Reply, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: fixture.twoClips.clip1Request, aim: .clip(fixture.clip1))) }
        let deadline = ContinuousClock.now + .seconds(2)
        while session.runningTurns.count < 1 && ContinuousClock.now < deadline { await Task.yield() }
        await session.send(.init(text: fixture.twoClips.clip2Request, aim: .clip(fixture.clip2)))
        await bothIn.wait()
        #expect(session.runningTurns.count == 2)
        release.open()
        await running.value
        await session.waitUntilIdle()

        let snapshot = barrier.values.withLock { $0 }
        #expect(snapshot.maxActive == 2)
        #expect(snapshot.maxPerClip[fixture.clip1] == 1)
        #expect(snapshot.maxPerClip[fixture.clip2] == 1)

        let turns = try #require(session.project.agentThread?.turns)
        #expect(turns.count == 2)
        let t1 = try #require(turns.first { $0.request.text == fixture.twoClips.clip1Request })
        let t2 = try #require(turns.first { $0.request.text == fixture.twoClips.clip2Request })
        #expect(t1.state == .pending && t2.state == .pending)
        #expect(t1.changes.count == 1 && t2.changes.count == 1)
        #expect(t1.check != nil && t2.check != nil)

        // Independent undo: undoing Clip 1 leaves Clip 2 intact with no overlap confirmation.
        let plan1 = try AgentTurns.planUndo(session.project, turnId: t1.id)
        #expect(!plan1.requiresConfirmation)
        let afterUndo1 = try AgentTurns.undo(session.project, plan: plan1)
        #expect(afterUndo1.clipControls.first { $0.clipId == fixture.clip1 } == nil)
        #expect(afterUndo1.clipControls.first { $0.clipId == fixture.clip2 } != nil)

        let plan2 = try AgentTurns.planUndo(afterUndo1, turnId: t2.id)
        #expect(!plan2.requiresConfirmation)
        let afterUndo2 = try AgentTurns.undo(afterUndo1, plan: plan2)
        #expect(afterUndo2.clipControls.first { $0.clipId == fixture.clip2 } == nil)
    }

    @Test func crossClipProposalIsRefusedWhileOtherClipRuns() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let barrier = BarrierState()
        let (bothIn, markIn) = AsyncStream<Void>.makeStream()
        let (releaseClip2, allowClip2) = AsyncStream<Void>.makeStream()
        let (clip1DoneStep1, markClip1Step1) = AsyncStream<Void>.makeStream()
        let clip1Attempts = Mutex(0)

        let badReply = reply("Trying Clip 2.", done: false, calls: [fixture.crossClipRefusal.badProposal])
        let fixedReply = reply("Fixed Clip 1.", done: true, calls: [fixture.crossClipRefusal.fixedProposal])
        let clip2Reply = reply("Done Clip 2.", done: true, calls: [fixture.crossClipRefusal.clip2Proposal])

        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                if Self.currentMessage(in: request.instruction).contains(fixture.crossClipRefusal.clip1Request) {
                    let attempt = clip1Attempts.withLock { n -> Int in n += 1; return n }
                    if attempt == 1 {
                        if barrier.enter(fixture.clip1) == 2 { markIn.yield(()); markIn.finish() }
                        for await _ in bothIn { break }
                        return RawCompletion(object: badReply, model: model, stop: .complete)
                    }
                    #expect(request.instruction.contains(fixture.crossClipRefusal.expectedRefusal))
                    markClip1Step1.yield(()); markClip1Step1.finish()
                    barrier.leave(fixture.clip1)
                    return RawCompletion(object: fixedReply, model: model, stop: .complete)
                } else {
                    if barrier.enter(fixture.clip2) == 2 { markIn.yield(()); markIn.finish() }
                    for await _ in releaseClip2 { break }
                    barrier.leave(fixture.clip2)
                    return RawCompletion(object: clip2Reply, model: model, stop: .complete)
                }
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: fixture.crossClipRefusal.clip1Request, aim: .clip(fixture.clip1))) }
        let deadline = ContinuousClock.now + .seconds(2)
        while session.runningTurns.count < 1 && ContinuousClock.now < deadline { await Task.yield() }
        await session.send(.init(text: fixture.crossClipRefusal.clip2Request, aim: .clip(fixture.clip2)))
        for await _ in clip1DoneStep1 { break }
        allowClip2.finish()
        await running.value
        await session.waitUntilIdle()

        let turns = try #require(session.project.agentThread?.turns)
        let t1 = try #require(turns.first { $0.request.text == fixture.crossClipRefusal.clip1Request })
        let t2 = try #require(turns.first { $0.request.text == fixture.crossClipRefusal.clip2Request })
        #expect(t1.steps.first?.ok == false)
        #expect(t1.steps.first?.digest.contains(fixture.crossClipRefusal.expectedRefusal) == true)
        #expect(t1.steps.last?.ok == true)
        #expect(t2.steps.allSatisfy { $0.ok })
        #expect(session.project.clipControls.first { $0.clipId == fixture.clip1 }?.speed == 1.2)
        #expect(session.project.clipControls.first { $0.clipId == fixture.clip2 } != nil)
    }

    @Test func spendHoldWaitsAtTheCapAndStartsWhenAnotherFinishes() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let spend = fixture.spendHoldAtCap
        let pool = AgentSpendPool(cap: usd(spend.capUSD))
        let barrier = BarrierState()
        let (twoStarted, markTwo) = AsyncStream<Void>.makeStream()
        let (releaseFirst, allowFirst) = AsyncStream<Void>.makeStream()
        let (releaseRest, allowRest) = AsyncStream<Void>.makeStream()

        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                for item in spend.requests where Self.currentMessage(in: request.instruction).contains(item.text) {
                    let active = barrier.enter(item.clipId)
                    if active == 2 { markTwo.yield(()); markTwo.finish() }
                    if item.clipId == fixture.clip1 {
                        for await _ in releaseFirst { break }
                    } else if item.clipId == fixture.clip2 {
                        for await _ in releaseRest { break }
                    }
                    barrier.leave(item.clipId)
                    return RawCompletion(object: .object(["say": .string(item.say), "calls": .array([]), "done": .bool(true)]),
                                         model: model, stop: .complete)
                }
                return RawCompletion(object: .object(["say": .string("Done"), "calls": .array([]), "done": .bool(true)]),
                                     model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "fixture", spendBudget: pool)
        let running = Task {
            await session.send(.init(text: spend.requests[0].text, aim: .clip(spend.requests[0].clipId)),
                               spendQuote: usd(spend.requests[0].quoteUSD))
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while session.runningTurns.count < 1 && ContinuousClock.now < deadline { await Task.yield() }
        await session.send(.init(text: spend.requests[1].text, aim: .clip(spend.requests[1].clipId)),
                           spendQuote: usd(spend.requests[1].quoteUSD))
        for await _ in twoStarted { break }
        await session.send(.init(text: spend.requests[2].text, aim: .clip(spend.requests[2].clipId)),
                           spendQuote: usd(spend.requests[2].quoteUSD))

        #expect(session.runningTurns.count == 2)
        #expect(pool.remaining == 0)
        let waiting = try #require(session.queuedRequests.first)
        #expect(waiting.request.text == spend.requests[2].text)
        #expect(waiting.placement == .waitingForCap(shortfallUSD: usd(spend.expectedShortfallUSD), remainingUSD: 0, capUSD: usd(spend.capUSD)))

        allowFirst.finish()
        let waitThird = ContinuousClock.now + .seconds(2)
        while session.queuedRequests.contains(where: { $0.request.text == spend.requests[2].text }) && ContinuousClock.now < waitThird {
            await Task.yield()
        }
        allowRest.finish()
        await running.value
        await session.waitUntilIdle()

        #expect(session.queuedRequests.isEmpty)
        #expect(pool.remaining == usd(spend.capUSD))
        #expect(session.project.agentThread?.turns.count == 3)
    }

    @Test func questionPausesOnlyOneClipAndQueuedSkillSurvivesFollowUpQuestion() async throws {
        let fixture = try FixtureLoader.decode(SkillQuestionFixture.self, at: "fixtures/agent-chat/replays/skill-queued-question.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let library = SkillLibrary.load(shared: try FixtureLoader.sharedRoot(), data: data)
        let skill = try #require(library.entries.first { $0.name == fixture.skillName }?.resolved)

        let (enteredFirst, markFirst) = AsyncStream<Void>.makeStream()
        let (releaseFirst, allowFirst) = AsyncStream<Void>.makeStream()
        let firstSeen = Mutex(0)
        let followUpSeen = Mutex(0)

        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                if current.contains(fixture.firstMessage) {
                    let count = firstSeen.withLock { n -> Int in n += 1; return n }
                    if count == 1 {
                        markFirst.yield(()); markFirst.finish()
                        for await _ in releaseFirst { break }
                        return RawCompletion(object: fixture.firstQuestion, model: model, stop: .complete)
                    }
                    return RawCompletion(object: .object(["say": .string(fixture.firstFinish), "calls": .array([]), "done": .bool(true)]),
                                         model: model, stop: .complete)
                }
                if current.contains(fixture.otherClipMessage) {
                    return RawCompletion(object: .object(["say": .string(fixture.otherClipFinish), "calls": .array([]), "done": .bool(true)]),
                                         model: model, stop: .complete)
                }
                if current.contains(fixture.followUpMessage) {
                    let count = followUpSeen.withLock { n -> Int in n += 1; return n }
                    if count == 1 {
                        return RawCompletion(object: fixture.followUpQuestion, model: model, stop: .complete)
                    }
                    return RawCompletion(object: .object(["say": .string(fixture.followUpFinish), "calls": .array([]), "done": .bool(true)]),
                                         model: model, stop: .complete)
                }
                return RawCompletion(object: .object(["say": .string(fixture.skillFinish), "calls": .array([]), "done": .bool(true)]),
                                     model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: fixture.firstMessage, aim: .clip(fixture.clip1))) }
        for await _ in enteredFirst { break }
        // Queue follow-up on Clip 1 while Turn 1 is still running.
        await session.send(.init(text: fixture.followUpMessage, aim: .clip(fixture.clip1)))
        // Release Turn 1 so it pauses on Question 1.
        allowFirst.finish()
        await running.value
        await session.waitUntilIdle()

        #expect(session.openQuestions.count == 1)
        #expect(session.queuedRequests.map(\.request.text) == [fixture.followUpMessage])

        // Send /skill while Question 1 is open: it is a new queued request behind followUp, NOT an answer!
        await session.send(.init(text: fixture.skillMessage, aim: .clip(fixture.clip1), skill: skill))
        #expect(session.openQuestions.count == 1)
        #expect(session.queuedRequests.map(\.request.text) == [fixture.followUpMessage, fixture.skillMessage])

        // Another clip runs and finishes while Clip 1 is paused on Question 1!
        await session.send(.init(text: fixture.otherClipMessage, aim: .clip(fixture.clip2)))
        await session.waitUntilIdle()
        #expect(session.project.agentThread?.turns.contains { $0.request.text == fixture.otherClipMessage && $0.state == .kept } == true)
        #expect(session.openQuestions.count == 1)

        // Answer Question 1 -> Turn 1 finishes -> followUp runs and asks Question 2 -> skill is STILL visibly queued!
        let q1 = try #require(session.openQuestions.first)
        await session.answer(turnID: q1.turnID, answer: .init(text: fixture.firstAnswer, aim: .clip(fixture.clip1)))
        await session.waitUntilIdle()
        #expect(session.openQuestions.count == 1)
        #expect(session.openQuestions.first?.question.text == "How tight?")
        #expect(session.queuedRequests.map(\.request.text) == [fixture.skillMessage])

        // Answer Question 2 -> followUp finishes -> skill runs as its own saved turn with skill intact and NO steering!
        let q2 = try #require(session.openQuestions.first)
        await session.answer(turnID: q2.turnID, answer: .init(text: fixture.followUpAnswer, aim: .clip(fixture.clip1)))
        await session.waitUntilIdle()

        let turns = try #require(session.project.agentThread?.turns)
        let skillTurn = try #require(turns.last)
        #expect(skillTurn.request.text == fixture.skillMessage)
        #expect(skillTurn.request.skill == skill)
        let skillInstruction = try #require(await connector.requests.last?.instruction)
        #expect(skillInstruction.contains("The creator's skill for this request: \(skill.name)\n\(skill.text)"))
        #expect(!skillInstruction.contains("The user added while you worked:"))
    }

    @Test func stoppingOneClipContinuesOtherAndStartsQueuedSameClip() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let barrier = BarrierState()
        let (bothIn, markBoth) = AsyncStream<Void>.makeStream()
        let (releaseClip2, allowClip2) = AsyncStream<Void>.makeStream()
        let (releaseClip1a, allowClip1a) = AsyncStream<Void>.makeStream()

        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                if current.contains("First on Clip 1") {
                    if barrier.enter(fixture.clip1) == 2 { markBoth.yield(()); markBoth.finish() }
                    defer { barrier.leave(fixture.clip1) }
                    for await _ in releaseClip1a { break }
                    return RawCompletion(object: .object(["say": .string("Never saved"), "calls": .array([]), "done": .bool(true)]),
                                         model: model, stop: .complete)
                }
                if current.contains("Second on Clip 1") {
                    _ = barrier.enter(fixture.clip1)
                    barrier.leave(fixture.clip1)
                    return RawCompletion(object: .object(["say": .string("Second done"), "calls": .array([]), "done": .bool(true)]),
                                         model: model, stop: .complete)
                }
                if barrier.enter(fixture.clip2) == 2 { markBoth.yield(()); markBoth.finish() }
                for await _ in releaseClip2 { break }
                barrier.leave(fixture.clip2)
                return RawCompletion(object: .object(["say": .string("Clip 2 done"), "calls": .array([]), "done": .bool(true)]),
                                     model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: "First on Clip 1", aim: .clip(fixture.clip1))) }
        let deadline = ContinuousClock.now + .seconds(2)
        while session.runningTurns.count < 1 && ContinuousClock.now < deadline { await Task.yield() }
        await session.send(.init(text: "Work on Clip 2", aim: .clip(fixture.clip2)))
        for await _ in bothIn { break }
        await session.send(.init(text: "Second on Clip 1", aim: .clip(fixture.clip1)))
        #expect(session.queuedRequests.map(\.request.text) == ["Second on Clip 1"])

        let clip1Turn = try #require(session.runningTurns.first { $0.scope == .clip(fixture.clip1) })
        session.stop(turnID: clip1Turn.id)
        allowClip1a.finish()

        let waitSecond = ContinuousClock.now + .seconds(2)
        while !session.queuedRequests.isEmpty && ContinuousClock.now < waitSecond { await Task.yield() }
        // Clip 2 must still be running untouched while Second on Clip 1 started!
        #expect(session.runningTurns.contains { $0.scope == .clip(fixture.clip2) })
        allowClip2.finish()
        await running.value
        await session.waitUntilIdle()

        let snap = barrier.values.withLock { $0 }
        #expect(snap.maxPerClip[fixture.clip1] == 1)
        let turns = try #require(session.project.agentThread?.turns)
        #expect(turns.first { $0.request.text == "First on Clip 1" }?.state == .stopped)
        #expect(turns.first { $0.request.text == "Second on Clip 1" }?.state == .kept)
        #expect(turns.first { $0.request.text == "Work on Clip 2" }?.state == .kept)
    }

    @Test func claudeModeRunsInParallelAndNeverAsks() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let question: JSONValue = .object(["text": .string("Should I trim?"), "answers": .array([.string("Yes"), .string("No")])])
        let barrier = BarrierState()
        let bothIn = AsyncGate()
        let release = AsyncGate()

        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                let isClip1 = Self.currentMessage(in: request.instruction).contains(fixture.twoClips.clip1Request)
                if barrier.enter(isClip1 ? fixture.clip1 : fixture.clip2) == 2 { bothIn.open() }
                await release.wait()
                barrier.leave(isClip1 ? fixture.clip1 : fixture.clip2)
                return RawCompletion(object: .object([
                    "say": .string(isClip1 ? fixture.twoClips.clip1Say : fixture.twoClips.clip2Say),
                    "calls": .array([isClip1 ? fixture.twoClips.clip1Proposal : fixture.twoClips.clip2Proposal]),
                    "done": .bool(true),
                    "question": question
                ]), model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "fixture", defaultMode: .claude)
        let running = Task { await session.send(.init(text: fixture.twoClips.clip1Request, aim: .clip(fixture.clip1))) }
        let deadline = ContinuousClock.now + .seconds(2)
        while session.runningTurns.count < 1 && ContinuousClock.now < deadline { await Task.yield() }
        await session.send(.init(text: fixture.twoClips.clip2Request, aim: .clip(fixture.clip2)))
        await bothIn.wait()
        release.open()
        await running.value
        await session.waitUntilIdle()

        #expect(session.openQuestions.isEmpty)
        #expect(barrier.values.withLock { $0.maxActive } == 2)
        #expect(session.project.agentThread?.turns.allSatisfy { $0.state == .kept } == true)
    }

    @Test func concurrentWordCutsUndoIndependentlyAndQueuedOverlapConfirms() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let barrier = BarrierState()
        let bothIn = AsyncGate()
        let releaseClip1 = AsyncGate()
        let releaseClip2 = AsyncGate()

        let c1Reply = reply("Cut Clip 1 filler.", calls: [fixture.overlapUndo.clip1Proposal])
        let c2Reply = reply("Cut Clip 2 filler.", calls: [fixture.overlapUndo.clip2Proposal])
        let c1SpeedReply = reply("Speed up Clip 1.", calls: [fixture.twoClips.clip1Proposal])
        let c1Speed2Reply = reply("Speed up Clip 1 more.", calls: [
            .object(["tool": .string("propose_timeline"), "args": .object([
                "clipId": .string(fixture.clip1),
                "reason": .string("Speed up Clip 1 more."),
                "speed": .object(["rate": .number(1.4)])
            ])])
        ])

        let connector = ScriptedConnector(script: (0..<4).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                if current.contains("Cut Clip 1") {
                    if barrier.enter(fixture.clip1) == 2 { bothIn.open() }
                    await releaseClip1.wait()
                    barrier.leave(fixture.clip1)
                    return RawCompletion(object: c1Reply, model: model, stop: .complete)
                }
                if current.contains("Cut Clip 2") {
                    if barrier.enter(fixture.clip2) == 2 { bothIn.open() }
                    await releaseClip2.wait()
                    barrier.leave(fixture.clip2)
                    return RawCompletion(object: c2Reply, model: model, stop: .complete)
                }
                if current.contains("Speed 1") {
                    return RawCompletion(object: c1SpeedReply, model: model, stop: .complete)
                }
                return RawCompletion(object: c1Speed2Reply, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let running = Task { await session.send(.init(text: "Cut Clip 1", aim: .clip(fixture.clip1))) }
        let deadline = ContinuousClock.now + .seconds(2)
        while session.runningTurns.count < 1 && ContinuousClock.now < deadline { await Task.yield() }
        let running2 = Task { await session.send(.init(text: "Cut Clip 2", aim: .clip(fixture.clip2))) }
        await bothIn.wait()
        releaseClip1.open()
        let clip1Saved = ContinuousClock.now + .seconds(2)
        while !session.project.edits.cutWordIds.contains(fixture.overlapUndo.clip1CutWordId) && ContinuousClock.now < clip1Saved {
            await Task.yield()
        }
        releaseClip2.open()
        await running.value
        await running2.value
        await session.waitUntilIdle()

        let cutTurns = try #require(session.project.agentThread?.turns)
        #expect(cutTurns.count == 2)
        #expect(session.project.edits.cutWordIds.contains(fixture.overlapUndo.clip1CutWordId))
        #expect(session.project.edits.cutWordIds.contains(fixture.overlapUndo.clip2CutWordId))
        let cut1 = try #require(cutTurns.first { $0.request.text == "Cut Clip 1" })
        #expect(cut1.changes.count == 1)
        withKnownIssue("Tracked by #110: per-member cutWordIds undo on macOS", isIntermittent: true) {
            let cutPlan = try AgentTurns.planUndo(session.project, turnId: cut1.id)
            #expect(cutPlan.requiresConfirmation == fixture.overlapUndo.expectedRequiresConfirmation)
            let afterCutUndo = try AgentTurns.undo(session.project, plan: cutPlan, confirmed: cutPlan.requiresConfirmation)
            #expect(!afterCutUndo.edits.cutWordIds.contains(fixture.overlapUndo.clip1CutWordId))
            for kept in fixture.overlapUndo.expectedKeptCutWordIdsAfterUndoClip1 {
                #expect(afterCutUndo.edits.cutWordIds.contains(kept))
            }
        }

        // Overlapping edits on the same clip's controls require Undo confirmation naming the later turn.
        await session.send(.init(text: "Speed 1", aim: .clip(fixture.clip1)))
        await session.send(.init(text: "Speed 2", aim: .clip(fixture.clip1)))
        await session.waitUntilIdle()
        let speed1 = try #require(session.project.agentThread?.turns.first { $0.request.text == "Speed 1" })
        let speed2 = try #require(session.project.agentThread?.turns.first { $0.request.text == "Speed 2" })
        let overlapPlan = try AgentTurns.planUndo(session.project, turnId: speed1.id)
        #expect(overlapPlan.requiresConfirmation)
        #expect(overlapPlan.dependants.map(\.turnId) == [speed2.id])
    }

    @Test func revisionRestoringSharedWordIsRefusedWhileOtherClipRuns() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let vector = fixture.revisionSharedWordRefusal
        if let idx = project.edits.clips.firstIndex(where: { $0.id == fixture.clip2 }) {
            project.edits.clips[idx].startWordId = vector.clip2StartWordId
        }

        let soloReply = reply("Cut shared word on Clip 1.", calls: [vector.soloProposal])
        let clip2Reply = reply("Warmed up Clip 2.", calls: [vector.clip2Proposal])
        let soloTurnID = Mutex<String?>(nil)
        let barrier = BarrierState()
        let bothIn = AsyncGate()
        let releaseRevision = AsyncGate()
        let releaseClip2 = AsyncGate()

        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                if current.contains(vector.soloRequest) {
                    return RawCompletion(object: soloReply, model: model, stop: .complete)
                }
                if current.contains(vector.revisionRequest) {
                    if barrier.enter(fixture.clip1) == 2 { bothIn.open() }
                    await releaseRevision.wait()
                    barrier.leave(fixture.clip1)
                    var callObj = vector.revisionProposal.aiObject ?? [:]
                    var argsObj = callObj["args"]?.aiObject ?? [:]
                    argsObj["revises"] = .string(soloTurnID.withLock { $0 ?? "" })
                    callObj["args"] = .object(argsObj)
                    let revReply: JSONValue = .object([
                        "say": .string("Tried to revise Clip 1."),
                        "done": .bool(true),
                        "calls": .array([.object(callObj)]),
                        "question": .null,
                        "next": .array([])
                    ])
                    return RawCompletion(object: revReply, model: model, stop: .complete)
                }
                if barrier.enter(fixture.clip2) == 2 { bothIn.open() }
                await releaseClip2.wait()
                barrier.leave(fixture.clip2)
                return RawCompletion(object: clip2Reply, model: model, stop: .complete)
            }
        })

        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: vector.soloRequest, aim: .clip(fixture.clip1)))
        await session.waitUntilIdle()
        #expect(session.project.edits.cutWordIds.contains(vector.sharedWordId))
        let t1 = try #require(session.project.agentThread?.turns.first { $0.request.text == vector.soloRequest })
        soloTurnID.withLock { $0 = t1.id }

        let run2 = Task { await session.send(.init(text: vector.clip2Request, aim: .clip(fixture.clip2))) }
        let startDeadline = ContinuousClock.now + .seconds(2)
        while session.runningTurns.count < 1 && ContinuousClock.now < startDeadline { await Task.yield() }
        let run1 = Task { await session.send(.init(text: vector.revisionRequest, aim: .clip(fixture.clip1))) }
        await bothIn.wait()

        releaseRevision.open()
        let revDeadline = ContinuousClock.now + .seconds(2)
        while !(session.project.agentThread?.turns.contains { $0.request.text == vector.revisionRequest && !$0.steps.isEmpty } ?? false) && ContinuousClock.now < revDeadline {
            await Task.yield()
        }
        #expect(session.project.edits.cutWordIds.contains(vector.sharedWordId))

        releaseClip2.open()
        await run1.value
        await run2.value
        await session.waitUntilIdle()

        let revTurn = try #require(session.project.agentThread?.turns.first { $0.request.text == vector.revisionRequest })
        #expect(revTurn.steps.contains { !$0.ok && $0.digest.contains(vector.expectedRefusal) })
        #expect(session.project.edits.cutWordIds.contains(vector.sharedWordId))
        #expect(!session.project.clipControls.contains { $0.clipId == fixture.clip1 && ($0.speed ?? 1.0) > 1.0 })
        #expect(session.project.clipControls.first(where: { $0.clipId == fixture.clip2 })?.colorGrade?.preset == "softSkin")
    }

    @Test func queuedSkillBehindQuestionSurvivesCloseAndReopen() async throws {
        let fixture = try FixtureLoader.decode(SkillQuestionFixture.self, at: "fixtures/agent-chat/replays/skill-queued-question.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let connector1 = ScriptedConnector(script: [
            { _, model in RawCompletion(object: fixture.firstQuestion, model: model, stop: .complete) }
        ])

        let session1 = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector1, model: "fixture")
        await session1.send(.init(text: fixture.firstMessage, aim: .clip(fixture.clip1)))
        #expect(session1.openQuestions.count == 1)

        let skill = ResolvedSkill(name: fixture.skillName, text: "Apply \(fixture.skillName).")
        await session1.send(.init(text: fixture.skillMessage, aim: .clip(fixture.clip1), skill: skill))
        #expect(session1.queuedRequests.count == 1)
        let persistedTurn = try #require(session1.project.agentThread?.turns.first { $0.state == .queued })
        #expect(persistedTurn.request.text == fixture.skillMessage)
        #expect(persistedTurn.request.skill?.name == fixture.skillName)
        #expect(persistedTurn.request.aim == .clip(fixture.clip1))

        // Queued turns write schema v10 and are refused by v9 readers and by v8 wire.
        let encoded = try ProjectJSON.encode(session1.project)
        let raw = try ProjectJSON.decoder().decode(JSONValue.self, from: encoded)
        #expect(raw[ai: "schemaVersion"] == .number(10))
        #expect(throws: VoxClipError.projectTooNew) {
            try ProjectMigrations.checkVersion(raw, maximumSupportedVersion: 9)
        }
        var downgraded = try ProjectJSON.decode(encoded)
        downgraded.schemaVersion = 8
        #expect(throws: (any Error).self) { try ProjectJSON.validate(downgraded) }

        // Close and reopen: project loader recovers interrupted turns but preserves queued turns, and nothing runs.
        let reopenedProject = AgentTurns.recoveringAfterRelaunch(try ProjectJSON.decode(encoded))
        let callsOnReopen = Mutex(0)
        let skillReply = reply(fixture.skillFinish)
        let connector2 = ScriptedConnector(script: [
            { _, model in
                callsOnReopen.withLock { $0 += 1 }
                return RawCompletion(object: skillReply, model: model, stop: .complete)
            }
        ])
        let session2 = try AgentChatSession(project: reopenedProject, shared: SharedResources.locate(), connector: connector2, model: "fixture")
        #expect(session2.queuedRequests.count == 1)
        #expect(session2.queuedRequests[0].request.text == fixture.skillMessage)
        #expect(session2.queuedRequests[0].request.skill?.name == fixture.skillName)
        #expect(session2.queuedRequests[0].request.aim == .clip(fixture.clip1))
        #expect(session2.needsResume)
        #expect(callsOnReopen.withLock { $0 } == 0)

        // Removing with × on another reopened copy drops the queued turn without running anything.
        let sessionRemove = try AgentChatSession(project: reopenedProject, shared: SharedResources.locate(), connector: connector2, model: "fixture")
        #expect(sessionRemove.removeQueued(id: sessionRemove.queuedRequests[0].id))
        #expect(sessionRemove.queuedRequests.isEmpty)
        #expect(!sessionRemove.needsResume)
        #expect(callsOnReopen.withLock { $0 } == 0)
        let afterRemoveRaw = try ProjectJSON.decoder().decode(JSONValue.self, from: ProjectJSON.encode(sessionRemove.project))
        #expect(afterRemoveRaw[ai: "schemaVersion"] == .number(8))

        // Pressing Resume starts the queued /skill and completes it.
        session2.resumeQueued()
        await session2.waitUntilIdle()
        #expect(callsOnReopen.withLock { $0 } == 1)
        #expect(session2.queuedRequests.isEmpty)
        #expect(!session2.needsResume)
        let completedTurn = try #require(session2.project.agentThread?.turns.first { $0.id == persistedTurn.id })
        #expect(completedTurn.state == .kept)
        let afterResumeRaw = try ProjectJSON.decoder().decode(JSONValue.self, from: ProjectJSON.encode(session2.project))
        #expect(afterResumeRaw[ai: "schemaVersion"] == .number(8))
    }

    @Test func closingChatReleasesPausedQuestionAndQueuedHoldsAndResumingReacquires() async throws {
        let fixture = try FixtureLoader.decode(SkillQuestionFixture.self, at: "fixtures/agent-chat/replays/skill-queued-question.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let pool = AgentSpendPool(cap: Decimal(2))
        let connector1 = ScriptedConnector(script: [
            { _, model in RawCompletion(object: fixture.firstQuestion, model: model, stop: .complete) }
        ])

        let session1 = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector1, model: "fixture",
                                            spendBudget: pool, spendQuote: { _ in Decimal(2) })
        await session1.send(.init(text: fixture.firstMessage, aim: .clip(fixture.clip1)))
        #expect(session1.openQuestions.count == 1)
        // A paused question holds nothing: answering it funds a new reply.
        #expect(pool.remaining == Decimal(2))

        let skill = ResolvedSkill(name: fixture.skillName, text: "Apply \(fixture.skillName).")
        await session1.send(.init(text: fixture.skillMessage, aim: .clip(fixture.clip1), skill: skill))
        #expect(session1.queuedRequests.count == 1)
        #expect(pool.remaining == Decimal(2))

        // Closing the chat clears the unanswered question and the queued request and holds nothing.
        session1.close()
        #expect(pool.remaining == Decimal(2))
        #expect(session1.openQuestions.isEmpty)

        // Reopening does not take a hold until the creator presses Resume; resuming reacquires the hold.
        let entered = AsyncGate()
        let release = AsyncGate()
        let skillReply = reply(fixture.skillFinish)
        let connector2 = ScriptedConnector(script: [
            { _, model in
                entered.open()
                await release.wait()
                return RawCompletion(object: skillReply, model: model, stop: .complete)
            }
        ])
        let reopened = AgentTurns.recoveringAfterRelaunch(session1.project)
        let session2 = try AgentChatSession(project: reopened, shared: SharedResources.locate(), connector: connector2, model: "fixture",
                                            spendBudget: pool, spendQuote: { _ in Decimal(2) })
        #expect(pool.remaining == Decimal(2))
        #expect(session2.needsResume)
        session2.resumeQueued()
        await entered.wait()
        #expect(pool.remaining == 0)
        release.open()
        await session2.waitUntilIdle()
        #expect(pool.remaining == Decimal(2))
    }

    @Test func cancellingOneTurnSendStopsOnlyThatTurnAndNeverOtherClip() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let reply1 = reply(fixture.twoClips.clip1Say, calls: [fixture.twoClips.clip1Proposal])
        let reply2 = reply(fixture.twoClips.clip2Say, calls: [fixture.twoClips.clip2Proposal])

        // Case 1: Cancel Clip 1's send while both Clip 1 and Clip 2 are running.
        do {
            let barrier = BarrierState()
            let bothIn = AsyncGate()
            let releaseClip2 = AsyncGate()
            let clip2Cancelled = Mutex(false)

            let connector = ScriptedConnector(script: (0..<2).map { _ in
                { request, model in
                    let current = Self.currentMessage(in: request.instruction)
                    if current.contains("Cancel Clip 1") {
                        if barrier.enter(fixture.clip1) == 2 { bothIn.open() }
                        try await Task.sleep(for: .seconds(30))
                        return RawCompletion(object: reply1, model: model, stop: .complete)
                    }
                    if barrier.enter(fixture.clip2) == 2 { bothIn.open() }
                    await releaseClip2.wait()
                    if Task.isCancelled { clip2Cancelled.withLock { $0 = true }; throw LLMError.cancelled }
                    barrier.leave(fixture.clip2)
                    return RawCompletion(object: reply2, model: model, stop: .complete)
                }
            })

            let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
            let send1 = Task { await session.send(.init(text: "Cancel Clip 1", aim: .clip(fixture.clip1))) }
            let startDeadline = ContinuousClock.now + .seconds(2)
            while session.runningTurns.count < 1 && ContinuousClock.now < startDeadline { await Task.yield() }
            let send2 = Task { await session.send(.init(text: "Keep Clip 2", aim: .clip(fixture.clip2))) }
            await bothIn.wait()

            send1.cancel()
            await send1.value

            #expect(!clip2Cancelled.withLock { $0 })
            #expect(session.runningTurns.contains { $0.scope == .clip(fixture.clip2) })
            releaseClip2.open()
            await send2.value
            await session.waitUntilIdle()

            #expect(!clip2Cancelled.withLock { $0 })
            #expect(session.project.clipControls.first(where: { $0.clipId == fixture.clip2 })?.colorGrade?.preset == "softSkin")
            #expect(session.project.agentThread?.turns.first(where: { $0.request.text == "Cancel Clip 1" })?.state == .stopped)
        }

        // Case 2: Cancel Clip 1's send after Clip 1 finishes while Clip 2 is still running.
        do {
            let barrier = BarrierState()
            let bothIn = AsyncGate()
            let releaseClip1 = AsyncGate()
            let releaseClip2 = AsyncGate()
            let clip2Cancelled = Mutex(false)

            let connector = ScriptedConnector(script: (0..<2).map { _ in
                { request, model in
                    let current = Self.currentMessage(in: request.instruction)
                    if current.contains("Finish Clip 1") {
                        if barrier.enter(fixture.clip1) == 2 { bothIn.open() }
                        await releaseClip1.wait()
                        barrier.leave(fixture.clip1)
                        return RawCompletion(object: reply1, model: model, stop: .complete)
                    }
                    if barrier.enter(fixture.clip2) == 2 { bothIn.open() }
                    await releaseClip2.wait()
                    if Task.isCancelled { clip2Cancelled.withLock { $0 = true }; throw LLMError.cancelled }
                    barrier.leave(fixture.clip2)
                    return RawCompletion(object: reply2, model: model, stop: .complete)
                }
            })

            let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
            let send1 = Task { await session.send(.init(text: "Finish Clip 1", aim: .clip(fixture.clip1))) }
            let startDeadline = ContinuousClock.now + .seconds(2)
            while session.runningTurns.count < 1 && ContinuousClock.now < startDeadline { await Task.yield() }
            let send2 = Task { await session.send(.init(text: "Keep Clip 2 running", aim: .clip(fixture.clip2))) }
            await bothIn.wait()

            releaseClip1.open()
            let clip1Deadline = ContinuousClock.now + .seconds(2)
            while !session.project.clipControls.contains(where: { $0.clipId == fixture.clip1 && ($0.speed ?? 1.0) > 1.0 }) && ContinuousClock.now < clip1Deadline {
                await Task.yield()
            }
            send1.cancel()
            await send1.value

            #expect(!clip2Cancelled.withLock { $0 })
            #expect(session.runningTurns.contains { $0.scope == .clip(fixture.clip2) })
            releaseClip2.open()
            await send2.value
            await session.waitUntilIdle()

            #expect(!clip2Cancelled.withLock { $0 })
            #expect(session.project.clipControls.first(where: { $0.clipId == fixture.clip2 })?.colorGrade?.preset == "softSkin")
        }
    }

    @Test func transientPreflightFailureStartsNextQueuedRequestImmediately() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let enteredFirst = AsyncGate()
        let releaseFirst = AsyncGate()
        let thirdRan = AsyncGate()
        let probeCalls = Mutex(0)
        let firstReply = reply("First done.")
        let thirdReply = reply("Third done.")

        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                if current.contains("First queued chain") {
                    enteredFirst.open()
                    await releaseFirst.wait()
                    return RawCompletion(object: firstReply, model: model, stop: .complete)
                }
                thirdRan.open()
                return RawCompletion(object: thirdReply, model: model, stop: .complete)
            }
        }, availability: {
            let count = probeCalls.withLock { n -> Int in n += 1; return n }
            return count == 2 ? .unavailable(reason: "Transient blip") : .ready
        })

        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let run1 = Task { await session.send(.init(text: "First queued chain", aim: .clip(fixture.clip1))) }
        await enteredFirst.wait()
        await session.send(.init(text: "Second fails preflight", aim: .clip(fixture.clip1)))
        await session.send(.init(text: "Third queued chain", aim: .clip(fixture.clip1)))
        #expect(session.queuedRequests.count == 2)

        releaseFirst.open()
        await thirdRan.wait()
        await run1.value
        await session.waitUntilIdle()

        #expect(session.queuedRequests.isEmpty)
        let turns = try #require(session.project.agentThread?.turns)
        #expect(turns.contains { $0.request.text == "First queued chain" && $0.state == AgentTurn.State.kept })
        #expect(turns.contains { $0.request.text == "Third queued chain" && $0.state == AgentTurn.State.kept })
        #expect(!turns.contains { $0.request.text == "Second fails preflight" })
    }

    private struct ChargeCases: Decodable {
        struct Case: Decodable {
            let name: String
            let connector: ConnectorID
            let model: String
            let quoteUSD: String
            let usage: [LLMUsage?]
            let chargeUSD: String
        }
        struct Money: Decodable {
            struct Usage: Decodable { let input: Int; let output: Int }
            let capUSD: String
            let usage: [Usage]?
            let spentUSD: String
            let remainingUSD: String?
            let reason: String?
            let remainingDuringAnswerUSD: String?
            let boughtEvents: [String]?
        }
        struct Sessions: Decodable {
            let pausePoolsSteerHolds: Money
            let unsentSteerAtQuestion: Money
            let answerPastTheCap: Money
            let answerFundsANewReply: Money
        }
        let label: String
        let eventUndoName: String
        let cases: [Case]
        let sessions: Sessions
    }

    private func sessionMoney() throws -> ChargeCases.Sessions {
        try FixtureLoader.decode(ChargeCases.self, at: "fixtures/agent-chat/chat-charge-cases.json").sessions
    }

    /// Starts a paid "First pass" on Clip 1 and allows spending when asked, so that turn holds its own quote.
    /// `replies` answers each request, numbered from 1; `running` ends when the turn stops or pauses.
    private func approvedPaidTurn(cap: Decimal, prepare: (inout Project) throws -> Void = { _ in },
                                  replies: @escaping @Sendable (Int, String) async throws -> RawCompletion)
        async throws -> (session: AgentChatSession, pool: AgentSpendPool, connector: ScriptedConnector, clip1: String, running: Task<Void, Never>) {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        try prepare(&project)
        let pool = AgentSpendPool(cap: cap)
        let calls = Mutex(0)
        let connector = ScriptedConnector(id: .anthropic, script: (0..<12).map { _ in
            { _, model in
                let count = calls.withLock { n -> Int in n += 1; return n }
                return try await replies(count, model)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "claude-sonnet-5-5", spendBudget: pool)
        await session.send(.init(text: "First pass", aim: .clip(fixture.clip1)))
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval, got \(session.status)")
            return (session, pool, connector, fixture.clip1, Task {})
        }
        let running = Task { await session.respond(to: approval, allow: true) }
        return (session, pool, connector, fixture.clip1, running)
    }

    private let shouldTrim: JSONValue = .object(["text": .string("Should I trim?"), "answers": .array([.string("Yes"), .string("No")])])

    @Test func chatChargeFollowsTheSharedCases() throws {
        let vector = try FixtureLoader.decode(ChargeCases.self, at: "fixtures/agent-chat/chat-charge-cases.json")
        let shared = try SharedResources.locate()
        for item in vector.cases {
            let charge = AgentChatPricing.chatChargeUSD(usage: item.usage, connector: item.connector, model: item.model,
                                                        shared: shared, quoteUSD: usd(item.quoteUSD))
            #expect(charge == usd(item.chargeUSD), "\(item.name)")
        }
    }

    @Test func paidChatReplyChargesTheBudgetSoTheNextSendWaitsAtTheCap() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let vector = try FixtureLoader.decode(ChargeCases.self, at: "fixtures/agent-chat/chat-charge-cases.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let pool = AgentSpendPool(cap: usd("0.06"))
        let connector = ScriptedConnector(id: .anthropic, replies: [reply("First pass done."), reply("Second pass done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "claude-sonnet-5-5", spendBudget: pool)

        await session.send(.init(text: "First pass", aim: .clip(fixture.clip1)))
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval, got \(session.status)")
            return
        }
        await session.respond(to: approval, allow: true)
        await session.waitUntilIdle()

        #expect(pool.remaining == 0)
        let first = try #require(session.project.agentThread?.turns.first)
        #expect(first.events.contains { $0.kind == .bought && $0.undoName == vector.eventUndoName && $0.target == vector.label })

        await session.send(.init(text: "Second pass", aim: .clip(fixture.clip1)))
        #expect(await connector.requests.count == 1)
        let waiting = try #require(session.queuedRequests.first)
        #expect(waiting.request.text == "Second pass")
        #expect(waiting.placement == .waitingForCap(shortfallUSD: usd("0.06"), remainingUSD: 0, capUSD: usd("0.06")))
    }

    /// A paid Clip 1 turn holds its quote and waits inside its first reply.
    private func paidTurnInFlight(cap: Decimal, replies: Int) async throws
        -> (AgentChatSession, AgentSpendPool, ScriptedConnector, AsyncGate, Task<String?, Never>, String) {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let pool = AgentSpendPool(cap: cap)
        let entered = AsyncGate()
        let release = AsyncGate()
        let calls = Mutex(0)
        let first = reply("First pass done.")
        let connector = ScriptedConnector(id: .anthropic, script: (0..<(replies + 1)).map { _ in
            { _, model in
                let count = calls.withLock { n -> Int in n += 1; return n }
                if count == 2 {
                    entered.open()
                    await release.wait()
                }
                return RawCompletion(object: first, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "claude-sonnet-5-5", spendBudget: pool)
        // Approve spending on a warm-up turn first (it charges its $0.06) so the paid turn starts at once.
        await session.send(.init(text: "Warm up", aim: .clip(fixture.clip2)))
        if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
        await session.waitUntilIdle()
        let running = Task { await session.send(.init(text: "First pass", aim: .clip(fixture.clip1))) }
        await entered.wait()
        return (session, pool, connector, release, running, fixture.clip1)
    }

    @Test func steeringAPaidTurnPastTheCapIsRefusedAndNothingIsSent() async throws {
        let (session, pool, connector, release, running, clip1) = try await paidTurnInFlight(cap: usd("0.12"), replies: 1)
        #expect(pool.remaining == 0)

        let refusal = await session.steer(.init(text: "Also trim the ending", aim: .clip(clip1)))
        #expect(refusal == "Needs $0.06 more — $0.00 left of $0.12 cap. Nothing was sent.")
        release.open()
        _ = await running.value
        await session.waitUntilIdle()

        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(!requests.contains { $0.instruction.contains("Also trim the ending") })
    }

    @Test func steeringAPaidTurnHoldsItsStepQuote() async throws {
        let (session, pool, _, release, running, clip1) = try await paidTurnInFlight(cap: 1, replies: 2)
        let before = pool.remaining

        let refusal = await session.steer(.init(text: "Also trim the ending", aim: .clip(clip1)))
        #expect(refusal == nil)
        #expect(pool.remaining == before - usd("0.06"))
        release.open()
        _ = await running.value
        await session.waitUntilIdle()
    }

    @Test func pausingSettlesTheFirstHoldAndDeliveredSteerHoldsAsOnePool() async throws {
        let money = try sessionMoney().pausePoolsSteerHolds
        let usage = try #require(money.usage).map { LLMUsage(input: $0.input, output: $0.output) }
        let entered = AsyncGate()
        let release = AsyncGate()
        let working = reply("Working on it.", done: false)
        let asking = reply("One question first.", question: shouldTrim)
        let (session, pool, connector, clip1, running) = try await approvedPaidTurn(cap: usd(money.capUSD)) { count, model in
            if count == 1 {
                entered.open()
                await release.wait()
                return RawCompletion(object: working, model: model, stop: .complete, usage: usage[0])
            }
            return RawCompletion(object: asking, model: model, stop: .complete, usage: usage[1])
        }
        await entered.wait()
        #expect(await session.steer(.init(text: "Also trim the ending", aim: .clip(clip1))) == nil)
        release.open()
        _ = await running.value
        await session.waitUntilIdle()

        let paused = try #require(session.openQuestions.first)
        #expect(await connector.requests.last?.instruction.contains("Also trim the ending") == true)
        // The steer was delivered, so both holds pay for the $0.09 together and neither keeps money reserved.
        #expect(pool.spent == usd(money.spentUSD))
        #expect(pool.remaining == usd(try #require(money.remainingUSD)))
        session.stop(turnID: paused.turnID)
        #expect(pool.remaining == usd(try #require(money.remainingUSD)))
    }

    @Test func aQuestionWithUnknownUsageNeverChargesAnUnsentSteer() async throws {
        let money = try sessionMoney().unsentSteerAtQuestion
        let entered = AsyncGate()
        let release = AsyncGate()
        let asking = reply("One question first.", question: shouldTrim)
        let (session, pool, connector, clip1, running) = try await approvedPaidTurn(cap: usd(money.capUSD)) { _, model in
            entered.open()
            await release.wait()
            return RawCompletion(object: asking, model: model, stop: .complete)
        }
        await entered.wait()
        #expect(await session.steer(.init(text: "Also trim the ending", aim: .clip(clip1))) == nil)
        release.open()
        _ = await running.value
        await session.waitUntilIdle()

        let paused = try #require(session.openQuestions.first)
        #expect(await connector.requests.count == 1)
        #expect(pool.spent == usd(money.spentUSD))
        #expect(pool.remaining == usd(try #require(money.remainingUSD)))
        session.stop(turnID: paused.turnID)
        #expect(pool.spent == usd(money.spentUSD))
        #expect(pool.remaining == usd(try #require(money.remainingUSD)))
        let turn = try #require(session.project.agentThread?.turns.first { $0.id == paused.turnID })
        #expect(turn.events.filter { $0.kind == .bought }.map(\.undoName) == ["Bought: Chat reply · $0.06"])
    }

    @Test func answeringAPaidQuestionPastTheCapIsRefusedAndNothingIsSent() async throws {
        let money = try sessionMoney().answerPastTheCap
        let asking = reply("One question first.", question: shouldTrim)
        let done = reply("Trimmed.")
        let (session, pool, connector, clip1, running) = try await approvedPaidTurn(cap: usd(money.capUSD)) { count, model in
            RawCompletion(object: count == 1 ? asking : done, model: model, stop: .complete)
        }
        await running.value
        await session.waitUntilIdle()
        let paused = try #require(session.openQuestions.first)
        #expect(pool.spent == usd(money.spentUSD))

        let refusal = await session.send(.init(text: "Yes", aim: .clip(clip1)))
        #expect(refusal == money.reason)
        #expect(await connector.requests.count == 1)
        #expect(session.openQuestions.map(\.turnID) == [paused.turnID])
        #expect(pool.spent == usd(money.spentUSD))
        #expect(pool.reserved == 0)
        session.stop(turnID: paused.turnID)
    }

    @Test func answeringAPaidQuestionHoldsAFreshReplyQuoteAndChargesOnlyThatReply() async throws {
        let money = try sessionMoney().answerFundsANewReply
        let entered = AsyncGate()
        let release = AsyncGate()
        let asking = reply("One question first.", question: shouldTrim)
        let done = reply("Trimmed.")
        let (session, pool, _, clip1, running) = try await approvedPaidTurn(cap: usd(money.capUSD)) { count, model in
            if count == 1 { return RawCompletion(object: asking, model: model, stop: .complete) }
            entered.open()
            await release.wait()
            return RawCompletion(object: done, model: model, stop: .complete)
        }
        await running.value
        await session.waitUntilIdle()
        let paused = try #require(session.openQuestions.first)

        let answering = Task { await session.send(.init(text: "Yes", aim: .clip(clip1))) }
        await entered.wait()
        #expect(pool.remaining == usd(try #require(money.remainingDuringAnswerUSD)))
        release.open()
        _ = await answering.value
        await session.waitUntilIdle()

        #expect(pool.spent == usd(money.spentUSD))
        #expect(pool.reserved == 0)
        let turn = try #require(session.project.agentThread?.turns.first { $0.id == paused.turnID })
        #expect(turn.events.filter { $0.kind == .bought }.map(\.undoName) == money.boughtEvents)
    }

    @Test func aRefusedTerminalSaveStillRecordsTheChargeDurably() async throws {
        struct Cases: Decodable {
            struct Refused: Decodable { let capUSD: String; let spentUSD: String; let evictedSpend: String }
            let refusedSave: Refused
        }
        let vector = try FixtureLoader.decode(Cases.self, at: "fixtures/agent-chat/evicted-spend-cases.json").refusedSave
        // A protected pending row fills the thread close to its 2 MiB cap, so the final checkpoint with its long
        // summary is refused while the running row still fits.
        let done = reply(String(repeating: "x", count: 600))
        let (session, pool, _, _, running) = try await approvedPaidTurn(cap: usd(vector.capUSD), prepare: { project in
            var thread = project.agentThread ?? AgentThread(id: "agent-\(project.id)")
            var pad = AgentTurn(id: "pad", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: ""),
                                connector: "anthropic", model: "claude-sonnet-5-5", state: .pending)
            thread.turns.append(pad)
            pad.request.text = String(repeating: "p", count: AgentThreadWire.maxBytes - (try AgentThreadWire.size(thread)) - 450)
            thread.turns[thread.turns.count - 1] = pad
            project.agentThread = thread
        }) { _, model in RawCompletion(object: done, model: model, stop: .complete) }
        await running.value
        await session.waitUntilIdle()

        #expect(pool.spent == usd(vector.spentUSD))
        #expect(!(session.project.agentThread?.turns.contains { $0.summary == String(repeating: "x", count: 600) } ?? true))
        // What a reopened editor counts: surviving bought events plus the thread's evicted spend.
        #expect(AgentSpend.spentUSD(in: session.project) == usd(vector.spentUSD))
        #expect(session.project.agentThread?.evictedSpend == vector.evictedSpend)
    }

    @Test func queuedSeatRequestIsRequotedAndHeldWhenTheCLISwitchesToAKey() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let pool = AgentSpendPool(cap: 5)
        let enteredFirst = AsyncGate()
        let releaseFirst = AsyncGate()
        let enteredFollowUp = AsyncGate()
        let releaseFollowUp = AsyncGate()
        let done = reply("Done.")
        let connector = ScriptedConnector(authMethod: "api_key", script: (0..<3).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                if current.contains("Tighten clip one") {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                if current.contains("Clip one follow-up") {
                    enteredFollowUp.open()
                    await releaseFollowUp.wait()
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "fixture", spendBudget: pool)
        await session.send(.init(text: "Warm up", aim: .clip(fixture.clip2)))
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval, got \(session.status)")
            return
        }
        await session.respond(to: approval, allow: true)
        await session.waitUntilIdle()
        let afterWarmUp = pool.remaining

        await connector.setAuthMethod("plan")
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1))) }
        await enteredFirst.wait()
        await session.send(.init(text: "Clip one follow-up", aim: .clip(fixture.clip1)))
        #expect(session.queuedRequests.map(\.spendQuoteUSD) == [0])
        await connector.setAuthMethod("api_key")
        releaseFirst.open()
        await enteredFollowUp.wait()

        let quote = AgentChatPricing.spendQuoteUSD(connector: .claudeCode, model: "fixture", shared: try SharedResources.locate(),
                                                   cliSignIn: .apiKey)
        #expect(quote > 0)
        // Clip one ran on the seat and released its hold; only the follow-up holds now.
        #expect(pool.remaining == afterWarmUp - quote)
        releaseFollowUp.open()
        await first.value
        await session.waitUntilIdle()
    }

    @Test func queuedSendIntoAFullChatIsRefusedInline() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let earlier = (1...199).map { index in
            AgentTurn(id: "t\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Earlier request \(index)"),
                      connector: "claude-code", model: "fixture", state: .pending)
        }
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: earlier)
        let enteredFirst = AsyncGate()
        let releaseFirst = AsyncGate()
        let log = CallLog()
        let done = reply("Done.")
        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                log.add(current)
                if current.contains("Tighten clip one") {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")

        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1))) }
        await enteredFirst.wait()
        let refusal = await session.send(.init(text: "Clip one follow-up", aim: .clip(fixture.clip1)))
        #expect(refusal == "This chat is full. Start a new chat or remove queued requests.")
        #expect(session.queuedRequests.isEmpty)

        releaseFirst.open()
        await first.value
        await session.waitUntilIdle()
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.request.text == "Clip one follow-up" })
        #expect(!log.all.contains { $0.contains("Clip one follow-up") })
    }

    @Test func refusedProposalSaveIsAFailedToolCall() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let proposal = reply(fixture.twoClips.clip1Say, done: false, calls: [fixture.twoClips.clip1Proposal])
        let stopped = reply("Stopped there.")
        let instructions = Mutex<[String]>([])
        let connector = ScriptedConnector(script: [proposal, stopped].map { next in
            { request, model in
                instructions.withLock { $0.append(request.instruction) }
                return RawCompletion(object: next, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        session.saveProposal = { _ in nil }

        await session.send(.init(text: fixture.twoClips.clip1Request, aim: .clip(fixture.clip1)))

        let turn = try #require(session.project.agentThread?.turns.first)
        let step = try #require(turn.steps.first { $0.tool == "propose_timeline" })
        #expect(!step.ok)
        #expect(step.digest.contains("This change couldn't be saved, so it wasn't made."))
        #expect(turn.changes.isEmpty)
        #expect(instructions.withLock { $0.last ?? "" }.contains("This change couldn't be saved, so it wasn't made."))
    }

    private final class CallLog: Sendable {
        private let calls = Mutex<[String]>([])
        func add(_ value: String) { calls.withLock { $0.append(value) } }
        var all: [String] { calls.withLock { $0 } }
    }

    /// Clip 1 runs on a CLI seat with a follow-up queued behind it. The CLI then switches to an API key and
    /// Clip 2's check asks for spending approval while Clip 1 still runs. Returns once Clip 1 has finished.
    private func approvalPendingWhenClipOneFinishes() async throws -> (AgentChatSession, CallLog) {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let enteredFirst = AsyncGate()
        let releaseFirst = AsyncGate()
        let log = CallLog()
        let done = reply("Done.")
        let connector = ScriptedConnector(script: (0..<4).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                log.add(current)
                if current.contains("Tighten clip one") {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1))) }
        await enteredFirst.wait()
        await session.send(.init(text: "Clip one follow-up", aim: .clip(fixture.clip1)))
        await connector.setAuthMethod("api_key")
        await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2)))
        let deadline = ContinuousClock.now + .seconds(5)
        while session.queuedRequests.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.queuedRequests.count == 2)
        releaseFirst.open()
        // Bounded: a promoted entry that never launches would keep clip one's scope busy forever.
        let finished = ContinuousClock.now + .seconds(5)
        while session.isRunning || log.all.count < 1, ContinuousClock.now < finished {
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = first
        return (session, log)
    }

    @Test func acceptingSpendLaunchesRequestsThatWaitedBehindTheCard() async throws {
        let (session, log) = try await approvalPendingWhenClipOneFinishes()
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval after clip one, got \(session.status)")
            return
        }
        await session.respond(to: approval, allow: true)
        await session.waitUntilIdle()

        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.contains { $0.request.text == "Clip one follow-up" && $0.state == .kept })
        #expect(turns.contains { $0.request.text == "Tighten clip two" && $0.state == .kept })
        #expect(session.queuedRequests.isEmpty)
        #expect(log.all.count == 3)
    }

    @Test func decliningSpendDropsTheRequestThatAskedAndKeepsTheRestQueued() async throws {
        let (session, log) = try await approvalPendingWhenClipOneFinishes()
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval after clip one, got \(session.status)")
            return
        }
        await session.respond(to: approval, allow: false)

        #expect(session.queuedRequests.map(\.request.text) == ["Clip one follow-up"])
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.filter { $0.state == .queued }.map(\.request.text) == ["Clip one follow-up"])
        #expect(!turns.contains { $0.request.text == "Tighten clip two" })
        #expect(!session.isRunning)
        #expect(log.all.count == 1)
    }

    @Test func sendWithCancellationAlreadyRequestedNeverStartsAParallelTurn() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let enteredFirst = AsyncGate()
        let releaseFirst = AsyncGate()
        let calls = Mutex<[String]>([])
        let done = reply("Done.")
        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                calls.withLock { $0.append(current) }
                if current.contains("Tighten clip one") {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")

        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1))) }
        await enteredFirst.wait()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2)))
        }
        await cancelled.value
        releaseFirst.open()
        await first.value
        await session.waitUntilIdle()

        #expect(!calls.withLock { $0 }.contains { $0.contains("Tighten clip two") })
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.request.text == "Tighten clip two" })
        #expect(session.queuedRequests.isEmpty)
    }

    @Test func sendCancelledWhileItsQuoteResolvesNeverStartsAParallelTurn() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let enteredFirst = AsyncGate()
        let releaseFirst = AsyncGate()
        let calls = Mutex<[String]>([])
        let done = reply("Done.")
        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                calls.withLock { $0.append(current) }
                if current.contains("Tighten clip one") {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        // The caller is cancelled while Clip 2's quote resolves, after send's first cancellation check.
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           spendQuote: { request in
                                               if request.text == "Tighten clip two" { withUnsafeCurrentTask { $0?.cancel() } }
                                               return 0
                                           })

        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1))) }
        await enteredFirst.wait()
        let second = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2))) }
        #expect(await second.value == nil)
        #expect(second.isCancelled)
        releaseFirst.open()
        await first.value
        await session.waitUntilIdle()

        #expect(!calls.withLock { $0 }.contains { $0.contains("Tighten clip two") })
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.request.text == "Tighten clip two" })
        #expect(session.queuedRequests.isEmpty)
    }

    @Test func aFullChatRefusalDuringPreflightStaysWithItsOwnRequest() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        // 199 protected rows: Clip 1's running row still fits, but no request can be saved while it waits.
        var thread = project.agentThread ?? AgentThread(id: "agent-\(project.id)")
        for index in 0..<199 {
            thread.turns.append(AgentTurn(id: "earlier-\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000),
                                          request: .init(text: "Earlier \(index)"), connector: "claude-code", model: "fixture", state: .pending))
        }
        project.agentThread = thread
        let enteredFirst = AsyncGate()
        let releaseFirst = AsyncGate()
        let calls = Mutex<[String]>([])
        let done = reply("Done.")
        let connector = ScriptedConnector(authMethod: "plan", script: (0..<3).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                calls.withLock { $0.append(current) }
                if current.contains("Tighten clip one") {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")

        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1))) }
        await enteredFirst.wait()
        // The CLI switches to a key: Clip 2 is admitted, then its preflight needs approval and can't be saved to wait.
        await connector.setAuthMethod("api_key")
        let clip2 = AgentTurn.Request(text: "Tighten clip two", aim: .clip(fixture.clip2))
        #expect(await session.send(clip2) == nil)
        var refused: [AgentChatSession.RefusedRequest] = []
        for _ in 0..<500 where refused.isEmpty {
            refused = session.takeRefusedRequests()
            if refused.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(refused == [.init(request: clip2, reason: AgentChatSession.chatFullReason)])
        #expect(session.status != .failed(AgentChatSession.chatFullReason))

        releaseFirst.open()
        await first.value
        await session.waitUntilIdle()
        #expect(!calls.withLock { $0 }.contains { $0.contains("Tighten clip two") })
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.request.text == "Tighten clip two" })
        #expect(session.takeRefusedRequests().isEmpty)
    }

    @Test func requestWaitingForFirstSpendApprovalIsSavedAsQueued() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let connector = ScriptedConnector(id: .anthropic, replies: [reply("Clip one done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")

        await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1)))
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval, got \(session.status)")
            return
        }
        let waiting = session.project.agentThread?.turns ?? []
        #expect(waiting.map(\.request.text) == ["Tighten clip one"])
        #expect(waiting.map(\.state) == [.queued])

        await session.respond(to: approval, allow: true)
        await session.waitUntilIdle()
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.map(\.id) == waiting.map(\.id))
        #expect(turns.map(\.state) == [.kept])
    }

    @Test func allowingSpendWhileAnotherClipIsStillCheckingStartsBothWithoutAskingAgain() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let firstChecking = AsyncGate()
        let releaseFirst = AsyncGate()
        let secondChecking = AsyncGate()
        let releaseSecond = AsyncGate()
        let probeCalls = Mutex(0)
        let firstReply = reply("Clip one done.")
        let secondReply = reply("Clip two done.")

        let connector = ScriptedConnector(id: .anthropic, script: (0..<2).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                return RawCompletion(object: current.contains("Tighten clip one") ? firstReply : secondReply,
                                     model: model, stop: .complete)
            }
        }, availability: {
            let count = probeCalls.withLock { n -> Int in n += 1; return n }
            if count == 1 {
                firstChecking.open()
                await releaseFirst.wait()
            }
            if count == 2 {
                secondChecking.open()
                await releaseSecond.wait()
            }
            return .ready
        })

        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let first = Task { await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1))) }
        await firstChecking.wait()
        await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2)))
        await secondChecking.wait()
        releaseFirst.open()
        await first.value
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected the first clip to ask for spending approval, got \(session.status)")
            releaseSecond.open()
            return
        }

        let allowed = Task { await session.respond(to: approval, allow: true) }
        await Task.yield()
        releaseSecond.open()
        await allowed.value
        await session.waitUntilIdle()

        if case .approvalRequired = session.status { Issue.record("Allow was lost: the second clip asked again") }
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.contains { $0.request.text == "Tighten clip one" && $0.state == .kept })
        #expect(turns.contains { $0.request.text == "Tighten clip two" && $0.state == .kept })
        #expect(session.queuedRequests.isEmpty)
    }
}
