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

        /// Waits for the gate, failing rather than hanging: false when it didn't open within `limit`.
        func wait(upTo limit: Duration) async -> Bool {
            let deadline = ContinuousClock.now + limit
            while !state.withLock({ $0.opened }) {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return true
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

    /// r16: a question ends its turn (#114), so the request queued behind it on the same clip starts at once and never
    /// answers it, and a /skill queues only behind a running same-clip turn. Another clip runs in parallel throughout.
    @Test func aQuestionEndsOnlyItsClipsTurnAndTheQueuedSkillRunsNext() async throws {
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
        // Queue follow-up on Clip 1 while Turn 1 is still running, then /skill behind it: a skill queues only behind a
        // running same-clip turn.
        await session.send(.init(text: fixture.followUpMessage, aim: .clip(fixture.clip1)))
        await session.send(.init(text: fixture.skillMessage, aim: .clip(fixture.clip1), skill: skill))
        #expect(session.queuedRequests.map(\.request.text) == [fixture.followUpMessage, fixture.skillMessage])

        // Another clip runs and finishes while Clip 1 still runs.
        await session.send(.init(text: fixture.otherClipMessage, aim: .clip(fixture.clip2)))
        func otherKept() -> Bool {
            session.project.agentThread?.turns.contains { $0.request.text == fixture.otherClipMessage && $0.state == .kept } == true
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !otherKept() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(otherKept())
        #expect(session.queuedRequests.map(\.request.text) == [fixture.followUpMessage, fixture.skillMessage])

        // Turn 1 asks Question 1 and ends -> follow-up starts at once, asks Question 2 and ends -> the skill runs next.
        allowFirst.finish()
        await running.value
        await session.waitUntilIdle()
        #expect(session.queuedRequests.isEmpty)
        // The skill's turn is the latest on Clip 1, so neither question is open any more.
        #expect(session.openQuestions.isEmpty)
        let asked = session.questions.values.map(\.text).sorted()
        #expect(asked == ["How tight?", "Which opening?"])
        let followUp = try #require(await connector.requests.first { Self.currentMessage(in: $0.instruction).contains(fixture.followUpMessage) })
        // A request queued before the question never answers it.
        #expect(!followUp.instruction.contains("You asked:"))
        #expect(await connector.requests.count == 4)

        let turns = try #require(session.project.agentThread?.turns)
        let skillTurn = try #require(turns.last)
        #expect(skillTurn.request.text == fixture.skillMessage)
        #expect(skillTurn.request.skill == skill)
        let skillInstruction = try #require(await connector.requests.last?.instruction)
        // The skill goes as data on the message's JSON line (#113, ADR-R57), never as prompt prose.
        #expect(!skillInstruction.contains("The creator's skill for this request:"))
        let skillLines = skillInstruction.components(separatedBy: "\n")
        let dataLine = try #require(skillLines.firstIndex(of: "CURRENT USER MESSAGE AND CONTEXT (data)"))
        let message = try JSONDecoder().decode(JSONValue.self, from: Data(skillLines[dataLine + 1].utf8))
        #expect(message[ai: "skill"][ai: "name"].aiString == skill.name)
        #expect(message[ai: "skill"][ai: "text"].aiString == skill.text)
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
        // Undoing Clip 1's cut keeps Clip 2's cut of a different word: per-member cutWordIds undo (#110, ADR-R55).
        let cutPlan = try AgentTurns.planUndo(session.project, turnId: cut1.id)
        #expect(cutPlan.requiresConfirmation == fixture.overlapUndo.expectedRequiresConfirmation)
        let afterCutUndo = try AgentTurns.undo(session.project, plan: cutPlan, confirmed: cutPlan.requiresConfirmation)
        #expect(!afterCutUndo.edits.cutWordIds.contains(fixture.overlapUndo.clip1CutWordId))
        for kept in fixture.overlapUndo.expectedKeptCutWordIdsAfterUndoClip1 {
            #expect(afterCutUndo.edits.cutWordIds.contains(kept))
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

    /// r16: a skill never waits on a question (#114), so this one waits on metered billing, as an ordinary held row.
    @Test func queuedSkillBehindQuestionSurvivesCloseAndReopen() async throws {
        let fixture = try FixtureLoader.decode(SkillQuestionFixture.self, at: "fixtures/agent-chat/replays/skill-queued-question.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let connector1 = ScriptedConnector(script: [
            { _, model in RawCompletion(object: fixture.firstQuestion, model: model, stop: .complete) }
        ])

        let session1 = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector1, model: "fixture")
        await session1.send(.init(text: fixture.firstMessage, aim: .clip(fixture.clip1)))
        #expect(session1.openQuestions.count == 1)

        await connector1.setAuthMethod("api_key")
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
        // A reader refuses a queued turn below v10 with the other v10 fields.
        var downgraded = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        downgraded["schemaVersion"] = 9
        let downgradedData = try JSONSerialization.data(withJSONObject: downgraded)
        #expect(throws: VoxClipError.projectUnreadable("agentThread: queued chat turns need schema version 10")) {
            try ProjectJSON.decode(downgradedData)
        }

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

    /// r16: a question ends its turn (#114) and lives only in its session, so closing clears it with the queued request,
    /// and the reopened chat shows no question. The skill waits on metered billing as an ordinary held row.
    @Test func closingChatClearsTheQuestionAndQueuedRequestUntilResume() async throws {
        let fixture = try FixtureLoader.decode(SkillQuestionFixture.self, at: "fixtures/agent-chat/replays/skill-queued-question.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let connector1 = ScriptedConnector(script: [
            { _, model in RawCompletion(object: fixture.firstQuestion, model: model, stop: .complete) }
        ])

        let session1 = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector1, model: "fixture")
        await session1.send(.init(text: fixture.firstMessage, aim: .clip(fixture.clip1)))
        #expect(session1.openQuestions.count == 1)

        await connector1.setAuthMethod("api_key")
        let skill = ResolvedSkill(name: fixture.skillName, text: "Apply \(fixture.skillName).")
        await session1.send(.init(text: fixture.skillMessage, aim: .clip(fixture.clip1), skill: skill))
        #expect(session1.queuedRequests.count == 1)
        #expect(session1.openQuestions.count == 1)

        // Closing the chat clears the unanswered question and the queued request.
        session1.close()
        #expect(session1.openQuestions.isEmpty)
        #expect(session1.queuedRequests.isEmpty)

        // Reopening starts nothing until the creator presses Resume.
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
        let session2 = try AgentChatSession(project: reopened, shared: SharedResources.locate(), connector: connector2, model: "fixture")
        #expect(session2.needsResume)
        #expect(!session2.isRunning)
        #expect(session2.openQuestions.isEmpty)
        session2.resumeQueued()
        await entered.wait()
        #expect(session2.runningTurns.count == 1)
        release.open()
        await session2.waitUntilIdle()
        #expect(session2.queuedRequests.isEmpty)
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

    /// #110's card acts on one change while another clip's turn runs, and #113's decision stamp and learnings block reach every
    /// request the parallel scheduler builds.
    @Test func undoingOneChangeWhileAnotherClipRunsKeepsBothAndTheNextRequestCarriesTheDecision() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let clip1Reply = reply(fixture.twoClips.clip1Say, calls: [fixture.twoClips.clip1Proposal])
        let clip2Reply = reply(fixture.twoClips.clip2Say, calls: [fixture.twoClips.clip2Proposal])
        let done = reply("Nothing else to change.")
        let enteredClip2 = AsyncGate()
        let release = AsyncGate()
        let enteredFollowUp = AsyncGate()
        let releaseFollowUp = AsyncGate()
        let log = CallLog()
        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                log.add(request.instruction)
                let current = Self.currentMessage(in: request.instruction)
                if current.contains("Anything else on clip one?") {
                    enteredFollowUp.open()
                    await releaseFollowUp.wait()
                }
                if current.contains(fixture.twoClips.clip2Request) {
                    enteredClip2.open()
                    await release.wait()
                    return RawCompletion(object: clip2Reply, model: model, stop: .complete)
                }
                return RawCompletion(object: current.contains(fixture.twoClips.clip1Request) ? clip1Reply : done, model: model, stop: .complete)
            }
        })
        let data = FileManager.default.temporaryDirectory.appending(path: "voxclip-learnings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        session.learnings = LearningsStore(data: data)
        await session.send(.init(text: fixture.twoClips.clip1Request, aim: .clip(fixture.clip1)))
        let t1 = try #require(session.project.agentThread?.turns.first)
        let change = try #require(t1.changes.first)
        let clip2Run = Task { await session.send(.init(text: fixture.twoClips.clip2Request, aim: .clip(fixture.clip2))) }
        await enteredClip2.wait()

        // The card's Undo on Clip 1's change lands while Clip 2's turn is still running: only Clip 1's work could publish over it.
        #expect(!session.mayPublishOver(turnID: t1.id, changeID: change.id))
        let decidedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let plan = try AgentTurns.planUndo(session.project, turnId: t1.id, changeId: change.id)
        session.updateProject(try AgentTurns.undo(session.project, plan: plan, at: decidedAt))
        release.open()
        _ = await clip2Run.value
        await session.waitUntilIdle()

        let turns = try #require(session.project.agentThread?.turns)
        let undone = try #require(turns.first { $0.id == t1.id })
        #expect(undone.reviewState(for: try #require(undone.changes.first)) == .undone)
        #expect(undone.changes.first?.decidedAt == decidedAt)
        #expect(session.project.clipControls.first { $0.clipId == fixture.clip1 } == nil)
        let t2 = try #require(turns.first { $0.request.text == fixture.twoClips.clip2Request })
        #expect(t2.state == .pending && t2.changes.count == 1)
        #expect(session.project.clipControls.first { $0.clipId == fixture.clip2 } != nil)

        let followUp = Task { await session.send(.init(text: "Anything else on clip one?", aim: .clip(fixture.clip1))) }
        await enteredFollowUp.wait()
        #expect(session.mayPublishOver(turnID: t1.id, changeID: change.id))
        releaseFollowUp.open()
        _ = await followUp.value
        let instructions = log.all
        #expect(instructions.count == 3)
        let blocks = instructions.map(Self.learningsBlock)
        #expect(blocks.allSatisfy { $0 != nil }, "Every request carries the learnings block")
        let decisions = blocks.last??[ai: "decisions"].aiArray ?? []
        #expect(decisions.contains { $0[ai: "changeId"] == .string(change.id) })
    }

    /// An edit sent from Notes while its clip has an open question never answers it (#102). r16: a question ends its turn
    /// (#114), so the edit starts at once as its own request, carries no question, and closes the question.
    @Test func aNotesEditWhileItsClipHasAnOpenQuestionStartsAsItsOwnRequest() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let (session, log, release, clip2Run, questionTurnID) = try await clipOneAskingWhileClipTwoRuns()
        let note = "At 0:01 in the take: use the lantern payoff."
        var accepted = 0
        let refusal = await session.send(.init(text: note, aim: .clip(fixture.clip1)), startsNewTurn: true) { accepted += 1 }
        #expect(refusal == nil)
        #expect(accepted == 1)
        // Another clip runs, so the send returns once accepted; the note starts in a free slot of its own.
        let deadline = ContinuousClock.now + .seconds(10)
        while !log.all.contains(where: { Self.currentMessage(in: $0).contains(note) }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let sent = try #require(log.all.first { Self.currentMessage(in: $0).contains(note) })
        #expect(!sent.contains("You asked:"))
        release.open()
        _ = await clip2Run.value
        await session.waitUntilIdle()
        let noteTurn = try #require(session.project.agentThread?.turns.first { $0.request.text == note })
        #expect(noteTurn.id != questionTurnID)
        #expect(noteTurn.state != .queued)
        #expect(session.openQuestions.isEmpty)
    }

    private nonisolated static func learningsBlock(_ instruction: String) -> JSONValue? {
        guard let heading = instruction.range(of: "SKILLS AND RECENT KEEP AND UNDO DECISIONS (data)\n") else { return nil }
        let line = instruction[heading.upperBound...].prefix { $0 != "\n" }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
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
        try #require(await enteredFirst.wait(upTo: .seconds(10)), "Clip 1 never reached its connector")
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

    @Test func notNowKeepsEveryWaitingRequestAndRunOnChecksThemAgain() async throws {
        let (session, log) = try await approvalPendingWhenClipOneFinishes()
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval after clip one, got \(session.status)")
            return
        }
        await session.respond(to: approval, allow: false)

        // Not Now closes the banner and drops nothing: both requests wait, saved and in the order they were sent, for Run on.
        #expect(session.queuedRequests.map(\.request.text) == ["Clip one follow-up", "Tighten clip two"])
        #expect(session.needsResume)
        let waiting = session.project.agentThread?.turns ?? []
        #expect(waiting.filter { $0.state == .queued }.map(\.request.text).sorted() == ["Clip one follow-up", "Tighten clip two"])
        if case .approvalRequired = session.status { Issue.record("Not Now left the banner open") }
        #expect(!session.isRunning)
        #expect(log.all.count == 1)

        // Not Now ended the hold (#112): Run on starts the saved queue, whose check asks again, and Allow runs it.
        session.resumeQueued()
        await session.waitUntilIdle()
        let again = try #require(session.approvalBanner)
        await session.respond(to: again, allow: true)
        await session.waitUntilIdle()
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.contains { $0.request.text == "Clip one follow-up" && $0.state == .kept })
        #expect(turns.contains { $0.request.text == "Tighten clip two" && $0.state == .kept })
        #expect(session.queuedRequests.isEmpty)
        #expect(log.all.count == 3)
    }

    /// Clip 1 waits on a question while Clip 2's first reply is held at a gate. Every instruction sent is logged.
    private func clipOneAskingWhileClipTwoRuns() async throws
        -> (session: AgentChatSession, log: CallLog, release: AsyncGate, clip2Run: Task<String?, Never>, questionTurnID: String) {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let log = CallLog()
        let enteredClip2 = AsyncGate()
        let release = AsyncGate()
        let asking = reply("One question first.", question: .object(["text": .string("Should I trim?"),
                                                                     "answers": .array([.string("Yes"), .string("No")])]))
        let done = reply("Done.")
        let connector = ScriptedConnector(script: (0..<4).map { _ in
            { request, model in
                log.add(request.instruction)
                let current = Self.currentMessage(in: request.instruction)
                if current.contains("Ask about clip one") { return RawCompletion(object: asking, model: model, stop: .complete) }
                if current.contains("Tighten clip two") {
                    enteredClip2.open()
                    await release.wait()
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Ask about clip one", aim: .clip(fixture.clip1)))
        let question = try #require(session.openQuestions.first)
        let clip2Run = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2))) }
        await enteredClip2.wait()
        return (session, log, release, clip2Run, question.turnID)
    }

    @Test func anAlreadyCancelledAnswerLeavesTheQuestionOpenAndSendsNothing() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let (session, log, release, clip2Run, questionTurnID) = try await clipOneAskingWhileClipTwoRuns()
        let card = try #require(session.openQuestions.first).turn
        let answering = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await session.send(.init(text: "Yes, trim the pause", aim: .clip(fixture.clip1)), answering: card)
        }
        _ = await answering.value
        #expect(session.openQuestions.map(\.turnID) == [questionTurnID])

        release.open()
        _ = await clip2Run.value
        await session.waitUntilIdle()
        #expect(session.openQuestions.map(\.turnID) == [questionTurnID])
        #expect(!log.all.contains { $0.contains("Yes, trim the pause") })
    }

    @Test func anAlreadyCancelledSteerAppendsNothingToTheRunningTurn() async throws {
        let (session, log, release, clip2Run, _) = try await clipOneAskingWhileClipTwoRuns()
        let calls = log.all.count
        let steering = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await session.steer(.init(text: "Also lift the music"))
        }
        #expect(await steering.value == nil)

        release.open()
        _ = await clip2Run.value
        await session.waitUntilIdle()
        #expect(!log.all.contains { $0.contains("Also lift the music") })
        #expect(log.all.count == calls)
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.request.text == "Also lift the music" })
    }

    /// Clip 1's turn ended with a question while Clips 2 and 3 are held at their first reply. A question holds no slot
    /// (#114), so a Clip 4 request takes the third and is held at the same gate once it reaches the connector.
    private func clipOneAskingWhileTwoOtherClipsRun() async throws
        -> (session: AgentChatSession, log: CallLog, release: AsyncGate, runs: [Task<String?, Never>], questionTurnID: String, clip4: String) {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let log = CallLog()
        let entered = [AsyncGate(), AsyncGate()]
        let release = AsyncGate()
        let asking = reply("One question first.", question: .object(["text": .string("Should I trim?"),
                                                                     "answers": .array([.string("Yes"), .string("No")])]))
        let done = reply("Done.")
        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { request, model in
                log.add(request.instruction)
                let current = Self.currentMessage(in: request.instruction)
                if current.contains("Ask about clip one") {
                    let answered = request.instruction.contains("Yes, trim the pause")
                    return RawCompletion(object: answered ? done : asking, model: model, stop: .complete)
                }
                if current.contains("Tighten clip two") { entered[0].open() }
                if current.contains("Tighten clip three") { entered[1].open() }
                if current.contains("Tighten clip") { await release.wait() }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Ask about clip one", aim: .clip(fixture.clip1)))
        let question = try #require(session.openQuestions.first)
        let runs = [Task { await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2))) },
                    Task { await session.send(.init(text: "Tighten clip three", aim: .clip(fixture.clip3))) }]
        for gate in entered { await gate.wait() }
        return (session, log, release, runs, question.turnID, fixture.clip4)
    }

    /// The first instruction whose current message is `text`.
    private func sentIndex(_ log: CallLog, _ text: String) -> Int? {
        log.all.firstIndex { Self.currentMessage(in: $0).contains(text) }
    }

    /// The first instruction that carries the answer anywhere.
    private func answerIndex(_ log: CallLog) -> Int? {
        log.all.firstIndex { $0.contains("Yes, trim the pause") }
    }

    /// r16: a question ends its turn (#114), so it holds no slot: with two other clips running, a fourth starts at once.
    @Test func aQuestionHoldsNoSlotSoAFourthClipStartsAtOnce() async throws {
        let (session, log, release, runs, questionTurnID, clip4) = try await clipOneAskingWhileTwoOtherClipsRun()
        let fourth = Task { await session.send(.init(text: "Tighten clip four", aim: .clip(clip4))) }
        let deadline = ContinuousClock.now + .seconds(5)
        while sentIndex(log, "Tighten clip four") == nil && ContinuousClock.now < deadline { await Task.yield() }
        #expect(sentIndex(log, "Tighten clip four") != nil)
        #expect(session.queuedRequests.isEmpty)
        #expect(session.openQuestions.map(\.turnID) == [questionTurnID])

        release.open()
        for run in runs { _ = await run.value }
        _ = await fourth.value
        await session.waitUntilIdle()
        #expect(session.openQuestions.map(\.turnID) == [questionTurnID])
    }

    /// r16 (decision 1): an answer is an ordinary request. With every slot busy it waits in the queue with its question, and
    /// goes out carrying "You asked:" once a slot frees.
    @Test func anAnswerWaitingBehindBusySlotsGoesOutWithItsQuestion() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let (session, log, release, runs, questionTurnID, clip4) = try await clipOneAskingWhileTwoOtherClipsRun()
        let card = try #require(session.openQuestions.first).turn
        let fourth = Task { await session.send(.init(text: "Tighten clip four", aim: .clip(clip4))) }
        let deadline = ContinuousClock.now + .seconds(5)
        while sentIndex(log, "Tighten clip four") == nil && ContinuousClock.now < deadline { await Task.yield() }
        #expect(await session.send(.init(text: "Yes, trim the pause", aim: .clip(fixture.clip1)), answering: card) == nil)
        #expect(session.queuedRequests.map(\.request.text) == ["Yes, trim the pause"])
        #expect(session.isAnswerWaiting(for: card))
        #expect(session.openQuestions.map(\.turnID) == [questionTurnID])
        #expect(answerIndex(log) == nil)

        release.open()
        for run in runs { _ = await run.value }
        _ = await fourth.value
        await session.waitUntilIdle()
        let answered = try #require(sentIndex(log, "Yes, trim the pause"))
        #expect(log.all[answered].contains(AgentChatSession.answerMessage(question: "Should I trim?", answer: "Yes, trim the pause")))
        #expect(session.openQuestions.isEmpty)
        let turns = try #require(session.project.agentThread?.turns)
        #expect(turns.first { $0.request.text == "Yes, trim the pause" }?.state == .kept)
        #expect(turns.first { $0.request.text == "Tighten clip four" }?.state == .kept)
    }

    @Test func aCancelledAnswerIsIgnoredWhileEverySlotIsBusy() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let (session, log, release, runs, questionTurnID, clip4) = try await clipOneAskingWhileTwoOtherClipsRun()
        let card = try #require(session.openQuestions.first).turn
        let fourth = Task { await session.send(.init(text: "Tighten clip four", aim: .clip(clip4))) }
        let deadline = ContinuousClock.now + .seconds(5)
        while sentIndex(log, "Tighten clip four") == nil && ContinuousClock.now < deadline { await Task.yield() }
        let answering = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await session.send(.init(text: "Yes, trim the pause", aim: .clip(fixture.clip1)), answering: card)
        }
        _ = await answering.value
        #expect(session.openQuestions.map(\.turnID) == [questionTurnID])
        #expect(session.queuedRequests.isEmpty)

        release.open()
        for run in runs { _ = await run.value }
        _ = await fourth.value
        await session.waitUntilIdle()
        #expect(session.openQuestions.map(\.turnID) == [questionTurnID])
        #expect(answerIndex(log) == nil)
    }


    /// Parks the next connector check after `arm()` until `release` opens.
    private final class StatusGate: Sendable {
        private let armed = Mutex(false)
        let entered = AsyncGate()
        let release = AsyncGate()
        func arm() { armed.withLock { $0 = true } }
        func check() async {
            let parked = armed.withLock { value -> Bool in
                defer { value = false }
                return value
            }
            if parked {
                entered.open()
                await release.wait()
            }
        }
    }

    /// 198 pending rows, then Clip 1 stops at its one-step limit (resumable) and Clip 2, sent beside it, finishes: the chat is
    /// full and Clip 1's stopped row is the oldest row it can evict.
    private func fullChatWithAResumableStop(gate: StatusGate, log: CallLog, clip3Entered: AsyncGate) async throws
        -> (session: AgentChatSession, connector: ScriptedConnector, stoppedID: String, keptID: String, clip3: String) {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: (1...198).map { index in
            AgentTurn(id: "t\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Earlier request \(index)"),
                      connector: "claude-code", model: "fixture", state: .pending)
        })
        let planning = reply("Planning.", done: false)
        let done = reply("Done.")
        let planned = AsyncGate()
        let clip2Sent = AsyncGate()
        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { request, model in
                let current = Self.currentMessage(in: request.instruction)
                log.add(current)
                if current.contains("Plan clip one") {
                    planned.open()
                    await clip2Sent.wait()
                    return RawCompletion(object: planning, model: model, stop: .complete)
                }
                if current.contains("Trim clip three") { clip3Entered.open() }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        }, availability: {
            await gate.check()
            return .ready
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           stepBudget: 1)
        let planningClip1 = Task { await session.send(.init(text: "Plan clip one", aim: .clip(fixture.clip1))) }
        await planned.wait()
        await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2)))
        clip2Sent.open()
        _ = await planningClip1.value
        await session.waitUntilIdle()
        let turns = try #require(session.project.agentThread?.turns)
        #expect(turns.count == 200)
        let stopped = try #require(turns.first { $0.request.text == "Plan clip one" })
        #expect(stopped.state == .stopped)
        let kept = try #require(turns.first { $0.request.text == "Tighten clip two" })
        return (session, connector, stopped.id, kept.id, fixture.clip3)
    }

    @Test func resumePinsItsRowWhileAnotherClipFillsTheChat() async throws {
        let gate = StatusGate()
        let log = CallLog()
        let clip3Entered = AsyncGate()
        let (session, _, stoppedID, keptID, clip3) = try await fullChatWithAResumableStop(gate: gate, log: log, clip3Entered: clip3Entered)

        gate.arm()
        let resuming = Task { await session.resume() }
        await gate.entered.wait()
        // Another clip's new row fills the chat while Resume still checks its connector.
        await session.send(.init(text: "Trim clip three", aim: .clip(clip3)))
        await clip3Entered.wait()
        let ids = (session.project.agentThread?.turns ?? []).map(\.id)
        #expect(ids.contains(stoppedID))
        #expect(!ids.contains(keptID))

        gate.release.open()
        await resuming.value
        await session.waitUntilIdle()
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.filter { $0.id == stoppedID }.count == 1)
        #expect(turns.filter { $0.request.text == "Plan clip one" }.count == 1)
        #expect(log.all.filter { $0.contains("Plan clip one") }.count == 2)
    }

    @Test func aStoppedTurnWhoseRowLeftTheHistoryIsRefusedOnResume() async throws {
        let log = CallLog()
        let (session, connector, stoppedID, _, clip3) = try await fullChatWithAResumableStop(gate: StatusGate(), log: log,
                                                                                            clip3Entered: AsyncGate())
        // The CLI now bills a key, so Resume's check stops at the spending approval: the turn stays stopped and resumable,
        // and nothing is queued or saved for it.
        await connector.setAuthMethod("api_key")
        await session.resume()
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected spending approval on Resume, got \(session.status)")
            return
        }
        #expect(session.queuedRequests.isEmpty)
        // A request sent while the banner shows is saved as queued, and its row evicts the stopped one.
        #expect(await session.send(.init(text: "Trim clip three", aim: .clip(clip3))) == nil)
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.id == stoppedID })

        // Allow resumes the turn its check stopped, but its row is gone, so Allow refuses it as a stale Resume and runs
        // the queue; nothing is left for a later Resume.
        await session.respond(to: approval, allow: true)
        await session.waitUntilIdle()
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == ["Plan clip one"])
        #expect(refused.map(\.reason) == [AgentChatSession.staleResumeReason])
        await session.resume()
        let turns = session.project.agentThread?.turns ?? []
        #expect(!turns.contains { $0.id == stoppedID || $0.request.text == "Plan clip one" })
        #expect(log.all.filter { $0.contains("Plan clip one") }.count == 1)
        #expect(turns.contains { $0.request.text == "Trim clip three" && $0.state == .kept })
        #expect(session.takeRefusedRequests().isEmpty)
    }

    @Test func aPlanCheckThatReturnsAfterTheThreadNeedsApprovalStartsNothing() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let gate = StatusGate()
        let log = CallLog()
        let done = reply("Done.")
        let connector = ScriptedConnector(script: (0..<4).map { _ in
            { request, model in
                log.add(Self.currentMessage(in: request.instruction))
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        }, availability: {
            await gate.check()
            return .ready
        })
        await connector.setAuthMethod("plan")
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        // Clip two's check parks while it reads the connector; clip one's check then finds key billing and holds the thread.
        gate.arm()
        let slow = Task { await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2))) }
        await gate.entered.wait()
        await connector.setAuthMethod("api_key")
        await session.send(.init(text: "Plan clip one", aim: .clip(fixture.clip1)))
        // Clip one's check runs beside the parked one; wait until it has put up the banner.
        let deadline = ContinuousClock.now + .seconds(10)
        while session.approvalBanner == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(session.approvalBanner != nil)

        // Clip two's check comes back with plan billing before Allow, say after a CLI sign-in change: nothing starts.
        await connector.setAuthMethod("plan")
        gate.release.open()
        await slow.value
        await session.waitUntilIdle()
        #expect(log.all.isEmpty)
        #expect(Set(session.queuedRequests.map(\.request.text)) == ["Plan clip one", "Tighten clip two"])
        #expect(session.approvalBanner != nil)
        session.close()
    }

    @Test func aQueuedRequestWhoseRunningRowCantBeSavedIsRefusedNotSent() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        var queued = AgentTurn(id: "waiting", createdAt: Date(timeIntervalSince1970: 1_795_790_000),
                               request: .init(text: "Tighten clip one. ", aim: .clip(fixture.clip1)), connector: "claude-code",
                               model: "fixture", state: .queued)
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [queued])
        // The saved queued row fits with 64 bytes to spare; as a running row under a longer model name it doesn't.
        let room: Int = AgentThreadWire.maxBytes - (try AgentThreadWire.size(try #require(project.agentThread))) - 64
        queued.request.text += String(repeating: "x", count: room)
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [queued])
        let done = reply("Done.")
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: done, model: model, stop: .complete) }],
                                          availability: { .ready })
        await connector.setAuthMethod("plan")
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: String(repeating: "m", count: 200))
        #expect(session.needsResume)
        session.resumeQueued()
        await session.waitUntilIdle()

        #expect(await connector.requests.isEmpty)
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.reason) == [AgentChatSession.chatFullReason])
        #expect(refused.map(\.request.text) == [queued.request.text])
        #expect(session.queuedRequests.isEmpty)
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.state == .running || $0.state == .queued })
        session.close()
    }

    @Test func aTurnWhoseFinalSaveDoesntFitLeavesNoRowRunning() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let at = Date(timeIntervalSince1970: 1_795_790_000)
        let request = AgentTurn.Request(text: "Tighten clip one", aim: .clip(fixture.clip1))
        var filler = AgentTurn(id: "filler", createdAt: at, request: .init(text: "Earlier request. "), connector: "claude-code",
                               model: "fixture", summary: "Done", state: .kept)
        filler.completedAt = at
        // The new request's running row fits with 200 bytes to spare; its 500-character summary doesn't.
        let reservation = AgentTurn(id: "turn-1", createdAt: at, request: request, connector: "claude-code", model: "fixture")
        let room: Int = AgentThreadWire.maxBytes - 200
            - (try AgentThreadWire.size(AgentThread(id: "agent-\(project.id)", turns: [filler, reservation])))
        filler.request.text += String(repeating: "x", count: room)
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [filler])
        let long: JSONValue = .object(["say": .string(String(repeating: "Trimmed. ", count: 55)), "calls": .array([]), "done": .bool(true)])
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: long, model: model, stop: .complete) }],
                                          availability: { .ready })
        await connector.setAuthMethod("plan")
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(request)
        await session.waitUntilIdle()

        #expect(await connector.requests.count == 1)
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.state == .running })
        #expect(session.project.agentThread?.turns.first?.id == "filler")
        guard case .failed = session.status else {
            Issue.record("Expected a failed save, got \(session.status)")
            return
        }
        session.close()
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
        #expect(refused.map(\.request) == [clip2] && refused.map(\.reason) == [AgentChatSession.chatFullReason])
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
        try #require(await firstChecking.wait(upTo: .seconds(10)), "Clip 1's check never started")
        await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2)))
        try #require(await secondChecking.wait(upTo: .seconds(10)), "Clip 2's check never started")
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
    @Test func overlappingChecksWaitForOneThreadApprovalAndNotNowDropsNeither() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let firstChecking = AsyncGate()
        let releaseFirst = AsyncGate()
        let secondChecking = AsyncGate()
        let releaseSecond = AsyncGate()
        let probeCalls = Mutex(0)
        let log = CallLog()
        let done = reply("Done.")
        let connector = ScriptedConnector(id: .anthropic, script: (0..<2).map { _ in
            { request, model in
                log.add(Self.currentMessage(in: request.instruction))
                return RawCompletion(object: done, model: model, stop: .complete)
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
        try #require(await firstChecking.wait(upTo: .seconds(10)), "Clip 1's check never started")
        await session.send(.init(text: "Tighten clip two", aim: .clip(fixture.clip2)))
        try #require(await secondChecking.wait(upTo: .seconds(10)), "Clip 2's check never started")
        releaseFirst.open()
        await first.value
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected the thread to need spending approval, got \(session.status)")
            releaseSecond.open()
            return
        }
        // The second check returns while the banner is open: it waits for the same approval.
        releaseSecond.open()
        let checked = ContinuousClock.now + .seconds(5)
        while session.isRunning && ContinuousClock.now < checked { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.queuedRequests.map(\.request.text).sorted() == ["Tighten clip one", "Tighten clip two"])

        await session.respond(to: approval, allow: false)
        #expect(session.queuedRequests.map(\.request.text).sorted() == ["Tighten clip one", "Tighten clip two"])
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.filter { $0.state == .queued }.map(\.request.text).sorted() == ["Tighten clip one", "Tighten clip two"])
        #expect(log.all.isEmpty)

        // Not Now ended the hold (#112): Run on starts the saved queue, whose check asks again, and Allow runs both.
        session.resumeQueued()
        await session.waitUntilIdle()
        let again = try #require(session.approvalBanner)
        await session.respond(to: again, allow: true)
        await session.waitUntilIdle()
        let finished = session.project.agentThread?.turns ?? []
        #expect(finished.filter { $0.state == .kept }.map(\.request.text).sorted() == ["Tighten clip one", "Tighten clip two"])
        #expect(log.all.count == 2)
    }

    /// r16: an answer is an ordinary request (#114). Typed while the thread needs approval, it waits as a queued row with
    /// its question, and after Allow it goes out carrying "You asked:". The question stays open until then.
    @Test func anAnswerTypedWhileTheThreadNeedsApprovalGoesOutAfterAllowWithItsQuestion() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let log = CallLog()
        let asking = reply("One question first.", question: .object(["text": .string("Should I trim?"),
                                                                     "answers": .array([.string("Yes"), .string("No")])]))
        let trimmed = reply("Trimmed.")
        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                log.add(request.instruction)
                let answered = request.instruction.contains("Yes, trim the pause")
                    || Self.currentMessage(in: request.instruction).contains("Tighten clip one")
                return RawCompletion(object: answered ? trimmed : asking, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        // Clip 3 asks on a CLI seat; then the seat becomes an API key and Clip 1's check finds metered billing.
        await session.send(.init(text: "Ask about clip three", aim: .clip(fixture.clip3)))
        let question = try #require(session.openQuestions.first)
        await connector.setAuthMethod("api_key")
        await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1)))
        guard case .approvalRequired(let approval) = session.status else {
            Issue.record("Expected the thread to need spending approval, got \(session.status)")
            return
        }
        // Even back on the plan, nothing is sent until Allow: the answer waits behind the hold and the question stays open.
        await connector.setAuthMethod("plan")
        #expect(await session.send(.init(text: "Yes, trim the pause", aim: .clip(fixture.clip3)), answering: question.turn) == nil)
        #expect(session.openQuestions.map(\.turnID) == [question.turnID])
        #expect(session.isAnswerWaiting(for: question.turn))
        #expect(answerIndex(log) == nil)
        #expect(session.queuedRequests.map(\.request.text) == ["Tighten clip one", "Yes, trim the pause"])
        if case .approvalRequired = session.status {} else { Issue.record("The banner should still ask, got \(session.status)") }

        // Allow runs the queue; the answer carries its question.
        await session.respond(to: approval, allow: true)
        await session.waitUntilIdle()
        let answered = try #require(sentIndex(log, "Yes, trim the pause"))
        #expect(log.all[answered].contains(AgentChatSession.answerMessage(question: "Should I trim?", answer: "Yes, trim the pause")))
        #expect(session.openQuestions.isEmpty)
        let turns = session.project.agentThread?.turns ?? []
        #expect(turns.contains { $0.request.text == "Tighten clip one" && $0.state == .kept })
        #expect(turns.contains { $0.request.text == "Yes, trim the pause" && $0.state == .kept })
    }

    @Test func aLearningReceiptSkipsTheQueuedRowAndCountsAfterItsRemovalAndReopening() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let asking = reply("One question first.", done: false, question: .object(["text": .string("Should I trim?"),
                                                                                  "answers": .array([.string("Yes"), .string("No")])]))
        let connector = ScriptedConnector(replies: [asking])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        // Clip 1 asks a question; a new request for Clip 1 then waits on metered billing (r16: a question holds nothing, #114),
        // so the last row is a removable request.
        await session.send(.init(text: "Ask about clip one", aim: .clip(fixture.clip1)))
        try #require(session.openQuestions.count == 1)
        await connector.setAuthMethod("api_key")
        await session.send(.init(text: "Tighten clip one", aim: .clip(fixture.clip1)), startsNewTurn: true)
        let queued = try #require(session.queuedRequests.first)
        try #require(session.project.agentThread?.turns.last?.state == .queued)

        // A priced learning whose source turn aged out of the history is approved: its receipt goes on a history row.
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$0.05", target: "Learning for Tighten", at: Date(timeIntervalSince1970: 1_795_790_000))
        let charged = AgentTurns.recordCharge(receipt, sourceTurnId: "aged-out", in: session.project)
        #expect(charged.agentThread?.turns.last?.events.isEmpty == true)
        session.updateProject(charged)

        #expect(session.removeQueued(id: queued.id))
        let reopened = AgentTurns.recoveringAfterRelaunch(try ProjectJSON.decode(ProjectJSON.encode(session.project)))
        #expect(AgentTurns.spentUSD(in: reopened) == Decimal(string: "0.05"))
        session.close()
    }

    @Test func withNoHistoryRowALearningReceiptGetsItsOwnKeptRow() throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Tighten clip one"),
                      connector: "claude-code", model: "fixture", state: .queued)
        ])
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$0.05", target: "Learning for Tighten", at: Date(timeIntervalSince1970: 1_795_790_100))
        var charged = AgentTurns.recordCharge(receipt, sourceTurnId: "aged-out", in: project)
        let turns = charged.agentThread?.turns ?? []
        #expect(turns.map(\.state) == [.kept, .queued])
        #expect(turns.first?.kind == .run && turns.first?.request.text == "Learning for Tighten")
        charged = try AgentTurns.removeQueued(charged, turnId: "t1")
        let reopened = AgentTurns.recoveringAfterRelaunch(try ProjectJSON.decode(ProjectJSON.encode(charged)))
        #expect(AgentTurns.spentUSD(in: reopened) == Decimal(string: "0.05"))
        // A receipt a queued row still holds from an earlier version moves to the history when the row is removed.
        var legacy = project
        legacy.agentThread?.turns.insert(AgentTurn(id: "t0", createdAt: Date(timeIntervalSince1970: 1_795_789_000),
                                                   request: .init(text: "Earlier"), connector: "claude-code", model: "fixture",
                                                   state: .kept), at: 0)
        legacy.agentThread?.turns[1].events = [receipt]
        let removed = try AgentTurns.removeQueued(legacy, turnId: "t1")
        #expect(removed.agentThread?.turns.map(\.id) == ["t0"])
        #expect(AgentTurns.spentUSD(in: removed) == Decimal(string: "0.05"))
    }

    /// r16 (decision 1): Stop during an answer's check holds the answer behind Run on with its question. The question stays
    /// open, nothing is sent or quoted, and Run on sends the answer carrying "You asked:".
    @Test func aStopDuringAnAnswersCheckHoldsTheAnswerWithItsQuestion() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let gate = StatusGate()
        let log = CallLog()
        let asking = reply("One question first.", question: .object(["text": .string("Should I trim?"),
                                                                     "answers": .array([.string("Yes"), .string("No")])]))
        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                log.add(request.instruction)
                return RawCompletion(object: asking, model: model, stop: .complete)
            }
        }, availability: {
            await gate.check()
            return .ready
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Ask about clip three", aim: .clip(fixture.clip3)))
        let question = try #require(session.openQuestions.first)
        gate.arm()
        let answering = Task {
            await session.send(.init(text: "Yes, trim the pause", aim: .clip(fixture.clip3)), answering: question.turn)
        }
        try #require(await gate.entered.wait(upTo: .seconds(10)), "The answer's check never started")
        session.stop()
        gate.release.open()
        _ = await answering.value
        await session.waitUntilIdle()

        #expect(session.openQuestions.map(\.turn) == [question.turn])
        #expect(!session.isRunning && !session.isBusy)
        #expect(session.isAnswerWaiting(for: question.turn))
        #expect(session.needsResume)
        #expect(session.takeRefusedRequests().isEmpty)
        #expect(answerIndex(log) == nil)

        session.resumeQueued()
        await session.waitUntilIdle()
        let answered = try #require(sentIndex(log, "Yes, trim the pause"))
        #expect(log.all[answered].contains(AgentChatSession.answerMessage(question: "Should I trim?", answer: "Yes, trim the pause")))
        #expect(!session.openQuestions.contains { $0.turn == question.turn })
    }

    @Test func aFullChatRefusesANewRequestOnItsOwnLineEvenWithAFreeSlot() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        var project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: (1...200).map { index in
            AgentTurn(id: "t\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Earlier request \(index)"),
                      connector: "ollama", model: "fixture", state: .pending)
        })
        let connector = ScriptedConnector(id: .ollama, authMethod: nil, replies: [reply("Done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let request = AgentTurn.Request(text: "Tighten clip one", aim: .clip(fixture.clip1))

        await session.send(request)
        await session.waitUntilIdle()
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request) == [request] && refused.map(\.reason) == [AgentChatSession.chatFullReason])
        #expect(await connector.requests.isEmpty)
        #expect(session.project.agentThread?.turns.count == 200)
        if case .failed(let reason) = session.status { Issue.record("The refusal showed as a failed turn: \(reason)") }
    }

    /// A steer onto a free clip frees the clip the run left, holds the clip it entered, and its proposal is isolated there (#145).
    @Test(.timeLimit(.minutes(2))) func aSteerMovesTheRunOntoTheClipItAimsAt() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let running = "Speed up Clip 1."
        let steer = "Warm the second clip."
        let queued = "Tighten clip one next."
        let behind = "Add a title on clip two."
        let other = "Leave clip three alone."
        let reading = reply("Reading.", done: false)
        let proposed = reply(fixture.twoClips.clip2Say, calls: [fixture.twoClips.clip2Proposal])
        let left = reply("Left it.")
        let done = reply("Done.")
        let step1 = AsyncGate()
        let step2 = AsyncGate()
        let otherIn = AsyncGate()
        let queuedIn = AsyncGate()
        let releaseStep1 = AsyncGate()
        let releaseStep2 = AsyncGate()
        let releaseOther = AsyncGate()
        let connector = ScriptedConnector(script: (0..<8).map { _ in
            { request, model in
                let message = Self.currentMessage(in: request.instruction)
                if message.contains(running), request.instruction.contains(steer) {
                    step2.open()
                    await releaseStep2.wait()
                    return RawCompletion(object: proposed, model: model, stop: .complete)
                }
                if message.contains(running) {
                    step1.open()
                    await releaseStep1.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                if message.contains(other) {
                    otherIn.open()
                    await releaseOther.wait()
                    return RawCompletion(object: left, model: model, stop: .complete)
                }
                if message.contains(queued) { queuedIn.open() }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture", stepBudget: 4)
        defer { releaseStep1.open(); releaseStep2.open(); releaseOther.open(); session.close() }
        let third = Task { await session.send(.init(text: other, aim: .clip(fixture.clip3))) }
        #expect(await otherIn.wait(upTo: .seconds(15)))
        let first = Task { await session.send(.init(text: running, aim: .clip(fixture.clip1))) }
        #expect(await step1.wait(upTo: .seconds(15)))
        let queuedSend = Task { await session.send(.init(text: queued, aim: .clip(fixture.clip1))) }
        #expect(await session.steer(.init(text: steer, aim: .clip(fixture.clip2))) == nil)
        releaseStep1.open()
        #expect(await queuedIn.wait(upTo: .seconds(15)))
        #expect(await step2.wait(upTo: .seconds(15)))
        let beside = Task { await session.send(.init(text: behind, aim: .clip(fixture.clip2))) }
        try await Task.sleep(for: .milliseconds(150))
        let early = await connector.requests.contains { Self.currentMessage(in: $0.instruction).contains(behind) }
        #expect(!early)
        releaseStep2.open()
        await first.value
        releaseOther.open()
        _ = await (third.value, queuedSend.value, beside.value)
        await session.waitUntilIdle()
        let turn = try #require(session.project.agentThread?.turns.first { $0.request.text == running })
        #expect(!turn.changes.isEmpty)
    }

    /// A steer onto a busy clip waits for that clip's turn, then builds from the project that turn left and runs ahead of its queue (#145).
    @Test(.timeLimit(.minutes(2))) func aSteerWaitsForTheClipItAimsAt() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let running = "Speed up Clip 1."
        let owner = "Warm up Clip 2."
        let steer = "Follow onto clip two."
        let queued = "Title clip two after."
        let reading = reply("Reading.", done: false)
        let followedReply = reply("Followed.")
        let owned = reply(fixture.twoClips.clip2Say, calls: [fixture.twoClips.clip2Proposal])
        let done = reply("Done.")
        let step1 = AsyncGate()
        let ownerIn = AsyncGate()
        let step2 = AsyncGate()
        let queuedIn = AsyncGate()
        let releaseStep1 = AsyncGate()
        let releaseOwner = AsyncGate()
        let releaseStep2 = AsyncGate()
        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { request, model in
                let message = Self.currentMessage(in: request.instruction)
                if message.contains(running), request.instruction.contains(steer) {
                    step2.open()
                    await releaseStep2.wait() // Held until the test has looked: its end starts the queued request.
                    return RawCompletion(object: followedReply, model: model, stop: .complete)
                }
                if message.contains(running) {
                    step1.open()
                    await releaseStep1.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                if message.contains(owner) {
                    ownerIn.open()
                    await releaseOwner.wait()
                    return RawCompletion(object: owned, model: model, stop: .complete)
                }
                if message.contains(queued) { queuedIn.open() }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture", stepBudget: 4)
        defer { releaseStep1.open(); releaseOwner.open(); releaseStep2.open(); session.close() }
        let first = Task { await session.send(.init(text: running, aim: .clip(fixture.clip1))) }
        #expect(await step1.wait(upTo: .seconds(15)))
        #expect(await session.steer(.init(text: steer, aim: .clip(fixture.clip2))) == nil)
        let second = Task { await session.send(.init(text: owner, aim: .clip(fixture.clip2))) }
        #expect(await ownerIn.wait(upTo: .seconds(15)))
        let queuedSend = Task { await session.send(.init(text: queued, aim: .clip(fixture.clip2))) }
        releaseStep1.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await connector.requests.filter { Self.currentMessage(in: $0.instruction).contains(running) }.count == 1)
        releaseOwner.open()
        #expect(await step2.wait(upTo: .seconds(15)))
        let followed = await connector.requests.last { Self.currentMessage(in: $0.instruction).contains(running) }
        #expect(followed?.instruction.contains(fixture.twoClips.clip2Say) == true)
        #expect(await connector.requests.contains { Self.currentMessage(in: $0.instruction).contains(queued) } == false)
        releaseStep2.open()
        await first.value
        await second.value
        #expect(await queuedIn.wait(upTo: .seconds(15)))
        await queuedSend.value
        await session.waitUntilIdle()
    }

    /// Three turns wait in a row: the first for Clip 2, the second for Clip 3. When Clip 3 frees, the second moves there, and the
    /// first takes the clip it left at once, not only when another turn ends (release review B).
    @Test(.timeLimit(.minutes(2))) func aMoveWakesTheTurnWaitingForTheClipItLeft() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let first = "Speed up Clip 1.", second = "Warm up Clip 2.", third = "Title Clip 3."
        let toTwo = "Follow onto clip two.", toThree = "Go on with clip three."
        let reading = reply("Reading.", done: false), done = reply("Done.")
        let firstIn = AsyncGate(), secondIn = AsyncGate(), thirdIn = AsyncGate()
        let firstMoved = AsyncGate(), secondMoved = AsyncGate()
        let releaseFirst = AsyncGate(), releaseSecond = AsyncGate(), releaseThird = AsyncGate(), releaseMoved = AsyncGate()
        let connector = ScriptedConnector(script: (0..<5).map { _ in
            { request, model in
                let message = Self.currentMessage(in: request.instruction)
                if message.contains(third) {
                    thirdIn.open()
                    await releaseThird.wait()
                } else if message.contains(first), request.instruction.contains(toTwo) {
                    firstMoved.open()
                } else if message.contains(second), request.instruction.contains(toThree) {
                    secondMoved.open()
                    await releaseMoved.wait()
                } else {
                    let isFirst = message.contains(first)
                    (isFirst ? firstIn : secondIn).open()
                    await (isFirst ? releaseFirst : releaseSecond).wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture", stepBudget: 4)
        defer { for gate in [releaseFirst, releaseSecond, releaseThird, releaseMoved] { gate.open() }; session.close() }
        let one = Task { await session.send(.init(text: first, aim: .clip(fixture.clip1))) }
        #expect(await firstIn.wait(upTo: .seconds(15)))
        #expect(await session.steer(.init(text: toTwo, aim: .clip(fixture.clip2))) == nil)
        let two = Task { await session.send(.init(text: second, aim: .clip(fixture.clip2))) }
        #expect(await secondIn.wait(upTo: .seconds(15)))
        #expect(await session.steer(.init(text: toThree, aim: .clip("fq-clip-3"))) == nil)
        let three = Task { await session.send(.init(text: third, aim: .clip("fq-clip-3"))) }
        #expect(await thirdIn.wait(upTo: .seconds(15)))
        releaseFirst.open()
        try await Task.sleep(for: .milliseconds(200))
        releaseSecond.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await connector.requests.count == 3)
        releaseThird.open()
        #expect(await secondMoved.wait(upTo: .seconds(15)))
        // The second turn's reply is still out, so only its move can have freed Clip 2.
        #expect(await firstMoved.wait(upTo: .seconds(5)))
        releaseMoved.open()
        await one.value
        await two.value
        await three.value
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().isEmpty)
        #expect(await connector.requests.count == 5)
    }

    /// Two steers that would wait on each other do not deadlock: the later one stays put and becomes its own request (#145).
    @Test(.timeLimit(.minutes(2))) func steeredRunsDoNotWaitOnEachOther() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let running = "Speed up Clip 1."
        let other = "Warm up Clip 2."
        let firstSteer = "Cover the whole project."
        let secondSteer = "Cover everything from clip two."
        let reading = reply("Reading.", done: false)
        let covered = reply("Covered.")
        let warmed = reply("Warmed.")
        let done = reply("Done.")
        let step1 = AsyncGate()
        let otherIn = AsyncGate()
        let followed = AsyncGate()
        let releaseStep1 = AsyncGate()
        let releaseOther = AsyncGate()
        let whole = AgentAim.words("tape", ids: ["w1"])
        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { request, model in
                let message = Self.currentMessage(in: request.instruction)
                if message.contains(running), request.instruction.contains(firstSteer) {
                    followed.open()
                    return RawCompletion(object: covered, model: model, stop: .complete)
                }
                if message.contains(running) {
                    step1.open()
                    await releaseStep1.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                if message.contains(other) {
                    otherIn.open()
                    await releaseOther.wait()
                    return RawCompletion(object: warmed, model: model, stop: .complete)
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture", stepBudget: 4)
        defer { releaseStep1.open(); releaseOther.open(); session.close() }
        let first = Task { await session.send(.init(text: running, aim: .clip(fixture.clip1))) }
        #expect(await step1.wait(upTo: .seconds(15)))
        #expect(await session.steer(.init(text: firstSteer, aim: whole)) == nil)
        let second = Task { await session.send(.init(text: other, aim: .clip(fixture.clip2))) }
        #expect(await otherIn.wait(upTo: .seconds(15)))
        releaseStep1.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await connector.requests.filter { Self.currentMessage(in: $0.instruction).contains(running) }.count == 1)
        #expect(await session.steer(.init(text: secondSteer, aim: whole)) == nil)
        releaseOther.open()
        #expect(await followed.wait(upTo: .seconds(15)))
        await first.value
        await second.value
        await session.waitUntilIdle()
        let requests = await connector.requests
        let followedIndex = requests.firstIndex { Self.currentMessage(in: $0.instruction).contains(running) && $0.instruction.contains(firstSteer) }
        let convertedIndex = requests.firstIndex { Self.currentMessage(in: $0.instruction).contains(secondSteer) }
        #expect(followedIndex != nil && convertedIndex != nil && followedIndex! < convertedIndex!)
    }

    private struct SteeredTurnsFixture: Decodable {
        struct MutualWait: Decodable {
            let clip1Request: String
            let clip1Steer: String
            let clip2Request: String
            let deferredSteers: [String]
            let wholeAim: AgentAim
            let expectedSends: [String]
            let expectedUnsentAfterStop: [String]
        }
        struct OwnChange: Decodable {
            let earlierRequest: String
            let earlierProposal: JSONValue
            let request: String
            let proposal: JSONValue
            let steer: String
            let steerProposal: JSONValue
            let expectedState: AgentTurn.State
            let expectedChanges: Int
        }
        struct QueuedRevise: Decodable {
            let revise: String
            let reviseProposal: JSONValue
            let wholeSteer: String
            let otherRequest: String
            let unrelatedClip: String
            let unrelatedRequest: String
            let expectedRefusal: String
            let expectedSpeed: Double
        }
        let project: String
        let clip1: String
        let clip2: String
        let mutualWait: MutualWait
        let ownChange: OwnChange
        let queuedRevise: QueuedRevise
    }

    @MainActor private struct MutualWaitRig {
        let session: AgentChatSession
        let connector: ScriptedConnector
        let vector: SteeredTurnsFixture.MutualWait
        let clip1: Task<Void, Never>
        let clip2: Task<Void, Never>
        let clip2Release: [AsyncGate]

        func close() {
            clip2Release.forEach { $0.open() }
            session.close()
        }
        /// The message of each request sent so far, in order.
        func sent() async -> [String] {
            await connector.requests.map { request in
                let message = AgentChatParallelReplayTests.currentMessage(in: request.instruction)
                return (vector.expectedSends + ["Finish with the whole project."]).first { message.contains($0) } ?? message
            }
        }
    }

    /// Clip 1 waits for the whole project behind Clip 2, whose turn takes three steps. A whole-project steer lands on Clip 2
    /// during its first step and another during its second; the rig returns with the third step in flight.
    private func deferTwoSteersOnClipTwo() async throws -> MutualWaitRig {
        let fixture = try FixtureLoader.decode(SteeredTurnsFixture.self, at: "fixtures/agent-chat/replays/steered-turns.json")
        let vector = fixture.mutualWait
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let reading = reply("Reading.", done: false)
        let done = reply("Done.")
        let clip1In = AsyncGate()
        let releaseClip1 = AsyncGate()
        let clip2In = (0..<3).map { _ in AsyncGate() }
        let clip2Release = (0..<3).map { _ in AsyncGate() }
        let calls = Mutex((clip1: 0, clip2: 0))
        let connector = ScriptedConnector(script: (0..<10).map { _ in
            { request, model in
                let message = Self.currentMessage(in: request.instruction)
                if message.contains(vector.clip1Request), calls.withLock({ $0.clip1 += 1; return $0.clip1 }) == 1 {
                    clip1In.open()
                    await releaseClip1.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                if message.contains(vector.clip2Request) {
                    let step = min(calls.withLock { $0.clip2 += 1; return $0.clip2 }, 3) - 1
                    clip2In[step].open()
                    await clip2Release[step].wait()
                    return RawCompletion(object: step == 2 ? done : reading, model: model, stop: .complete)
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let first = Task { await session.send(.init(text: vector.clip1Request, aim: .clip(fixture.clip1))); return }
        #expect(await clip1In.wait(upTo: .seconds(15)))
        #expect(await session.steer(.init(text: vector.clip1Steer, aim: vector.wholeAim)) == nil)
        let second = Task { await session.send(.init(text: vector.clip2Request, aim: .clip(fixture.clip2))); return }
        #expect(await clip2In[0].wait(upTo: .seconds(15)))
        releaseClip1.open()
        try await Task.sleep(for: .milliseconds(200))
        for (step, steer) in vector.deferredSteers.enumerated() {
            #expect(await session.steer(.init(text: steer, aim: vector.wholeAim)) == nil)
            clip2Release[step].open()
            #expect(await clip2In[step + 1].wait(upTo: .seconds(15)))
        }
        // Clip 2 went on without them: neither steer is part of any step it sent.
        let requests = await connector.requests
        #expect(!requests.contains { request in vector.deferredSteers.contains { request.instruction.contains($0) } })
        return MutualWaitRig(session: session, connector: connector, vector: vector, clip1: first, clip2: second, clip2Release: clip2Release)
    }

    /// Two turns that would wait on each other: the later one goes on for several steps without its deferred steers, and each
    /// of them then goes out once as its own request, in the order they were accepted.
    @Test(.timeLimit(.minutes(5))) func steersDeferredDuringAMultiStepReplyEachGoOutOnce() async throws {
        let rig = try await deferTwoSteersOnClipTwo()
        defer { rig.close() }
        rig.clip2Release[2].open()
        await rig.clip1.value
        await rig.clip2.value
        await rig.session.waitUntilIdle()
        #expect(await rig.sent() == rig.vector.expectedSends)
        #expect(rig.session.takeRefusedRequests().isEmpty)
        #expect(rig.session.queuedRequests.isEmpty)
    }

    /// Stop during a later step hands back each deferred steer once, in the order they were accepted.
    @Test(.timeLimit(.minutes(5))) func stopQuotesEachDeferredSteerOnce() async throws {
        let rig = try await deferTwoSteersOnClipTwo()
        defer { rig.close() }
        let sent = await rig.connector.requests.count
        rig.session.stop()
        rig.clip2Release[2].open()
        await rig.clip1.value
        await rig.clip2.value
        await rig.session.waitUntilIdle()
        let unsent = rig.session.takeRefusedRequests()
        #expect(unsent.map(\.request.text) == rig.vector.expectedUnsentAfterStop)
        #expect(unsent.allSatisfy { $0.reason == AgentChatSession.stoppedBeforeSentReason })
        #expect(await rig.connector.requests.count == sent)
        #expect(rig.session.queuedRequests.isEmpty)
    }

    /// A steer that would move the turn never overtakes one the turn already deferred, even once the other turn stopped
    /// waiting: both become requests, in the order they were accepted.
    @Test(.timeLimit(.minutes(5))) func aLaterMoveNeverOvertakesADeferredSteer() async throws {
        let rig = try await deferTwoSteersOnClipTwo()
        defer { rig.close() }
        let later = "Finish with the whole project."
        rig.session.stop(turnID: try #require(rig.session.runningTurns.first { $0.requestText == rig.vector.clip1Request }?.id))
        await rig.clip1.value
        #expect(await rig.session.steer(.init(text: later, aim: rig.vector.wholeAim)) == nil)
        rig.clip2Release[2].open()
        await rig.clip2.value
        await rig.session.waitUntilIdle()
        #expect(await Array(rig.sent().dropFirst(4)) == rig.vector.deferredSteers + [later])
    }

    /// A turn steered onto Clip 2 still owns the change it made on Clip 1: a decision on that change waits until the turn ends,
    /// while an earlier turn's change on Clip 1 stays editable.
    @Test(.timeLimit(.minutes(5))) func aSteeredTurnsOwnChangeWaitsWhileOtherChangesOnItsOldClipStayEditable() async throws {
        let fixture = try FixtureLoader.decode(SteeredTurnsFixture.self, at: "fixtures/agent-chat/replays/steered-turns.json")
        let vector = fixture.ownChange
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let cut = reply("Cut it.", calls: [vector.earlierProposal])
        let sped = reply("Sped up Clip 1.", done: false, calls: [vector.proposal])
        let looking = reply("Looking again.", done: false)
        let warmed = reply("Warmed up Clip 2.", calls: [vector.steerProposal])
        let secondIn = AsyncGate()
        let releaseSecond = AsyncGate()
        let steeredIn = AsyncGate()
        let releaseSteered = AsyncGate()
        let calls = Mutex(0)
        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { request, model in
                if Self.currentMessage(in: request.instruction).contains(vector.earlierRequest) {
                    return RawCompletion(object: cut, model: model, stop: .complete)
                }
                if request.instruction.contains(vector.steer) {
                    steeredIn.open()
                    await releaseSteered.wait()
                    return RawCompletion(object: warmed, model: model, stop: .complete)
                }
                if calls.withLock({ $0 += 1; return $0 }) == 1 { return RawCompletion(object: sped, model: model, stop: .complete) }
                secondIn.open()
                await releaseSecond.wait()
                return RawCompletion(object: looking, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        defer { releaseSecond.open(); releaseSteered.open(); session.close() }
        await session.send(.init(text: vector.earlierRequest, aim: .clip(fixture.clip1)))
        let running = Task { await session.send(.init(text: vector.request, aim: .clip(fixture.clip1))) }
        #expect(await secondIn.wait(upTo: .seconds(15)))
        func row(_ text: String) throws -> AgentTurn { try #require(session.project.agentThread?.turns.first { $0.request.text == text }) }
        let old = try row(vector.earlierRequest)
        let own = try row(vector.request)
        let oldChange = try #require(old.changes.first)
        let ownChange = try #require(own.changes.first)
        #expect(session.mayPublishOver(turnID: own.id, changeID: ownChange.id))
        #expect(session.mayPublishOver(turnID: old.id, changeID: oldChange.id))

        #expect(await session.steer(.init(text: vector.steer, aim: .clip(fixture.clip2))) == nil)
        releaseSecond.open()
        #expect(await steeredIn.wait(upTo: .seconds(15)))
        #expect(!session.mayPublishOver(turnID: old.id, changeID: oldChange.id))
        #expect(session.mayPublishOver(turnID: own.id, changeID: ownChange.id))

        releaseSteered.open()
        _ = await running.value
        await session.waitUntilIdle()
        let ended = try row(vector.request)
        #expect(ended.state == vector.expectedState)
        #expect(ended.changes.count == vector.expectedChanges)
        #expect(!session.mayPublishOver(turnID: own.id, changeID: ownChange.id))
    }

    /// Answers each message from its own list of replies. Every call waits until the test releases it.
    private final class GatedReplies: Sendable {
        private let replies: [String: [JSONValue]]
        private let state = Mutex((sent: [String](), gates: [String: AsyncGate]()))
        init(_ replies: [String: [JSONValue]]) { self.replies = replies }

        var sent: [String] { state.withLock { $0.sent } }
        private func gate(_ kind: String, _ text: String, _ call: Int) -> AsyncGate {
            state.withLock { state in
                let key = "\(kind) \(call) \(text)"
                if let gate = state.gates[key] { return gate }
                let gate = AsyncGate()
                state.gates[key] = gate
                return gate
            }
        }
        func arrived(_ text: String, _ call: Int) async throws {
            try #require(await gate("in", text, call).wait(upTo: .seconds(60)), "Timed out waiting for call \(call) of \(text)")
        }
        func release(_ text: String, _ calls: Int...) { for call in calls { gate("out", text, call).open() } }
        func releaseAll() { for text in replies.keys { for call in 1...8 { gate("out", text, call).open() } } }

        func connector() -> ScriptedConnector {
            ScriptedConnector(script: (0..<12).map { _ in
                { request, model in
                    let message = AgentChatParallelReplayTests.currentMessage(in: request.instruction)
                    let text = try #require(self.replies.keys.first { message.contains($0) })
                    let call = self.state.withLock { state in
                        state.sent.append(text)
                        return state.sent.filter { $0 == text }.count
                    }
                    self.gate("in", text, call).open()
                    await self.gate("out", text, call).wait()
                    let list = try #require(self.replies[text])
                    return RawCompletion(object: list[min(call, list.count) - 1], model: model, stop: .complete)
                }
            })
        }
    }

    @MainActor private struct SourceTurnRig {
        let session: AgentChatSession
        let script: GatedReplies
        let resuming: Task<Void, Never>
        let changeAim: AgentAim
        let fixture: SteeredTurnsFixture

        var source: String { fixture.ownChange.request }
        var clip1: AgentAim { .clip(fixture.clip1) }
        var clip2: AgentAim { .clip(fixture.clip2) }
        var speed: Double? { session.project.clipControls.first { $0.clipId == fixture.clip1 }?.speed }
        func row(_ text: String) throws -> AgentTurn { try #require(session.project.agentThread?.turns.first { $0.request.text == text }) }
        func until(_ what: String, _ condition: @MainActor () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(condition(), "Timed out waiting for \(what)")
        }
        func ends(_ text: String) async throws {
            try await until("the end of \(text)") {
                session.project.agentThread?.turns.contains { $0.request.text == text && $0.state != .running && $0.state != .queued } == true
            }
        }
        func idle() async throws {
            await resuming.value
            try await until("the chat to go idle") { !session.isBusy }
        }
        func close() {
            script.releaseAll()
            session.close()
        }
    }

    /// The source turn changed Clip 1's speed, ran out of steps and was continued: its first resumed step is in flight on
    /// Clip 1. `after` are its replies from that step on.
    private func continuedSourceTurn(budget: Int, after: (SteeredTurnsFixture) -> [JSONValue],
                                     others: (SteeredTurnsFixture) -> [String: [JSONValue]]) async throws -> SourceTurnRig {
        let fixture = try FixtureLoader.decode(SteeredTurnsFixture.self, at: "fixtures/agent-chat/replays/steered-turns.json")
        let source = fixture.ownChange.request
        var replies = others(fixture)
        replies[source] = [reply("Sped up Clip 1.", done: false, calls: [fixture.ownChange.proposal])]
            + Array(repeating: reply("Looking.", done: false), count: budget - 1) + after(fixture)
        let script = GatedReplies(replies)
        let session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(fixture.project)), shared: SharedResources.locate(),
                                           connector: script.connector(), model: "fixture", stepBudget: budget)
        for call in 1...budget { script.release(source, call) }
        await session.send(.init(text: source, aim: .clip(fixture.clip1)))
        await session.waitUntilIdle()
        #expect(session.status == .budget(budget))
        let row = try #require(session.project.agentThread?.turns.first)
        let change = try #require(row.changes.first)
        let resuming = Task { await session.resume() }
        try await script.arrived(source, budget + 1)
        return .init(session: session, script: script, resuming: resuming, changeAim: .change(row.id, change: change.id), fixture: fixture)
    }

    /// A Revise queued behind the turn that made its change stays queued when a steer moves that turn to another clip, and goes
    /// out once the turn ended. Both edits are saved, whichever reply is ready first, and while a request on an unrelated clip
    /// still runs.
    @Test(.timeLimit(.minutes(5)), arguments: [(true, false), (false, false), (false, true)])
    func aQueuedReviseWaitsForTheTurnThatMadeTheChange(reviseReplyFirst: Bool, unrelatedRuns: Bool) async throws {
        let rig = try await continuedSourceTurn(budget: 2) {
            [reply("Looking.", done: false), reply("Warmed up Clip 2.", calls: [$0.ownChange.steerProposal])]
        } others: {
            [$0.queuedRevise.revise: [reply("Slowed it.", calls: [$0.queuedRevise.reviseProposal])],
             $0.queuedRevise.unrelatedRequest: [reply("Checked.")]]
        }
        defer { rig.close() }
        let text = rig.fixture.queuedRevise.revise
        let unrelated = rig.fixture.queuedRevise.unrelatedRequest
        #expect(await rig.session.send(.init(text: text, aim: rig.changeAim)) == nil)
        #expect(await rig.session.steer(.init(text: rig.fixture.ownChange.steer, aim: rig.clip2)) == nil)
        rig.script.release(rig.source, 3)
        try await rig.script.arrived(rig.source, 4)
        if unrelatedRuns {
            #expect(await rig.session.send(.init(text: unrelated, aim: .clip(rig.fixture.queuedRevise.unrelatedClip))) == nil)
            try await rig.script.arrived(unrelated, 1)
        }
        if reviseReplyFirst {
            rig.script.release(text, 1)
            // Time for the request to go out and end, if anything let it start now.
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(try rig.row(rig.source).state == .running)
        rig.script.release(rig.source, 4)
        try await rig.ends(rig.source)
        rig.script.release(text, 1)
        try await rig.ends(text)
        #expect(rig.session.isBusy == unrelatedRuns)
        rig.script.release(unrelated, 1)
        try await rig.idle()
        #expect(rig.script.sent.filter { $0 != unrelated } == [rig.source, rig.source, rig.source, rig.source, text])
        #expect(try rig.row(rig.source).state == .pending)
        #expect(try rig.row(rig.source).changes.count == 2)
        #expect(rig.session.project.clipControls.contains { $0.clipId == rig.fixture.clip2 })
        #expect(rig.speed == rig.fixture.queuedRevise.expectedSpeed)
        #expect(try rig.row(text).state == .kept)
        #expect(rig.session.takeRefusedRequests().isEmpty)
    }

    /// A Revise sent while its source turn waits for spending approval goes out only after Allow resumed that turn and it
    /// ended, though a steer moved it to another clip meanwhile.
    @Test(.timeLimit(.minutes(5))) func aReviseSentDuringApprovalWaitsForTheResumedTurn() async throws {
        let fixture = try FixtureLoader.decode(SteeredTurnsFixture.self, at: "fixtures/agent-chat/replays/steered-turns.json")
        let own = fixture.ownChange
        let source = own.request
        let text = fixture.queuedRevise.revise
        let script = GatedReplies([
            source: [reply("Sped up Clip 1.", done: false, calls: [own.proposal]), reply("Looking.", done: false),
                     reply("Warmed up Clip 2.", calls: [own.steerProposal])],
            text: [reply("Slowed it.", calls: [fixture.queuedRevise.reviseProposal])],
        ])
        let connector = script.connector()
        let session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(fixture.project)), shared: SharedResources.locate(),
                                           connector: connector, model: "fixture")
        defer {
            script.releaseAll()
            session.close()
        }
        func row(_ request: String) throws -> AgentTurn { try #require(session.project.agentThread?.turns.first { $0.request.text == request }) }
        func until(_ what: String, _ condition: @MainActor () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(condition(), "Timed out waiting for \(what)")
        }
        let sending = Task { await session.send(.init(text: source, aim: .clip(fixture.clip1))) }
        try await script.arrived(source, 1)
        await connector.setAuthMethod(CLISignIn.apiKey.rawValue)
        script.release(source, 1)
        try await until("the approval banner") { session.approvalBanner != nil && !session.isBusy }
        _ = await sending.value
        let stopped = try row(source)
        let change = try #require(stopped.changes.first)
        #expect(await session.send(.init(text: text, aim: .change(stopped.id, change: change.id))) == nil)
        let approval = try #require(session.approvalBanner)
        let allowing = Task { await session.respond(to: approval, allow: true) }
        try await script.arrived(source, 2)
        #expect(await session.steer(.init(text: own.steer, aim: .clip(fixture.clip2))) == nil)
        script.release(text, 1)
        script.release(source, 2)
        try await script.arrived(source, 3)
        // Time for the Revise to go out and end, if anything let it start now.
        try await Task.sleep(for: .milliseconds(300))
        script.release(source, 3)
        #expect(await allowing.value == nil)
        try await until("both requests") { !session.isBusy }
        #expect(script.sent == [source, source, source, text])
        #expect(try row(source).state == .pending)
        #expect(try row(source).changes.count == 2)
        #expect(try row(text).state == .kept)
        #expect(session.project.clipControls.first { $0.clipId == fixture.clip1 }?.speed == fixture.queuedRevise.expectedSpeed)
        #expect(session.takeRefusedRequests().isEmpty)
    }

    /// A running turn steered onto another running turn's change can't revise it early, and its next step waits for that turn
    /// to end, though it stays on its own clip.
    @Test(.timeLimit(.minutes(5))) func aSteerAimedAtARunningTurnsChangeWaitsForThatTurn() async throws {
        let rig = try await continuedSourceTurn(budget: 2) {
            [reply("Looking.", done: false), reply("Warmed up Clip 2.", calls: [$0.ownChange.steerProposal])]
        } others: {
            [$0.queuedRevise.otherRequest: [reply("Slowed it.", done: false, calls: [$0.queuedRevise.reviseProposal]),
                                            reply("Slowed it.", calls: [$0.queuedRevise.reviseProposal])]]
        }
        defer { rig.close() }
        let other = rig.fixture.queuedRevise.otherRequest
        #expect(await rig.session.steer(.init(text: rig.fixture.ownChange.steer, aim: rig.clip2)) == nil)
        rig.script.release(rig.source, 3)
        try await rig.script.arrived(rig.source, 4)
        #expect(await rig.session.send(.init(text: other, aim: rig.clip1)) == nil)
        try await rig.script.arrived(other, 1)
        #expect(await rig.session.steer(.init(text: rig.fixture.queuedRevise.revise, aim: rig.changeAim)) == nil)
        rig.script.release(other, 1)
        try await rig.until("the first step's result") {
            rig.session.project.agentThread?.turns.first { $0.request.text == other }?.steps.count == 1
        }
        #expect(try rig.row(other).steps.first?.digest.contains(rig.fixture.queuedRevise.expectedRefusal) == true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.script.sent.filter { $0 == other }.count == 1)
        #expect(try rig.row(rig.source).state == .running)
        rig.script.release(rig.source, 4)
        try await rig.script.arrived(other, 2)
        #expect(try rig.row(rig.source).state == .pending)
        #expect(try rig.row(rig.source).changes.count == 2)
        rig.script.release(other, 2)
        try await rig.idle()
        #expect(rig.speed == rig.fixture.queuedRevise.expectedSpeed)
        #expect(try rig.row(rig.source).state == .pending)
        #expect(try rig.row(rig.source).changes.count == 2)
        #expect(rig.session.takeRefusedRequests().isEmpty)
    }

    /// The source turn waits for the whole project behind another turn, which is steered onto the source turn's change: neither
    /// waits on the other. The later steer becomes its own request and goes out after both ended.
    @Test(.timeLimit(.minutes(5))) func aSteerOntoTheChangeOfATurnWaitingBackIsDeferred() async throws {
        let rig = try await continuedSourceTurn(budget: 3) { _ in
            [reply("Looking.", done: false), reply("Looking.", done: false), reply("Checked.")]
        } others: {
            [$0.queuedRevise.otherRequest: [reply("Tidying.", done: false), reply("Tidied.")],
             $0.queuedRevise.revise: [reply("Slowed it.", calls: [$0.queuedRevise.reviseProposal])]]
        }
        defer { rig.close() }
        let other = rig.fixture.queuedRevise.otherRequest
        let text = rig.fixture.queuedRevise.revise
        #expect(await rig.session.steer(.init(text: rig.fixture.ownChange.steer, aim: rig.clip2)) == nil)
        rig.script.release(rig.source, 4)
        try await rig.script.arrived(rig.source, 5)
        #expect(await rig.session.steer(.init(text: rig.fixture.queuedRevise.wholeSteer, aim: rig.fixture.mutualWait.wholeAim)) == nil)
        #expect(await rig.session.send(.init(text: other, aim: rig.clip1)) == nil)
        try await rig.script.arrived(other, 1)
        rig.script.release(rig.source, 5)
        // The source turn's next step finds Clip 1 taken and waits.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await rig.session.steer(.init(text: text, aim: rig.changeAim)) == nil)
        rig.script.release(other, 1, 2)
        rig.script.release(rig.source, 6)
        rig.script.release(text, 1)
        try await rig.idle()
        #expect(Array(rig.script.sent.dropFirst(5)) == [other, other, rig.source, text])
        #expect(rig.speed == rig.fixture.queuedRevise.expectedSpeed)
        #expect(try rig.row(rig.source).state == .pending)
        #expect(try rig.row(rig.source).changes.count == 1)
        #expect(rig.session.takeRefusedRequests().isEmpty)
    }

    /// Stop while a steer is waiting for its clip quotes that steer and sends nothing more for the turn (#145).
    @Test(.timeLimit(.minutes(2))) func stoppingASteerThatIsWaitingQuotesIt() async throws {
        let fixture = try FixtureLoader.decode(ParallelFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let project = try ProjectJSON.decode(FixtureLoader.data(fixture.project))
        let running = "Speed up Clip 1."
        let owner = "Warm up Clip 2."
        let steer = "Follow onto clip two."
        let reading = reply("Reading.", done: false)
        let warmed = reply("Warmed.")
        let done = reply("Done.")
        let step1 = AsyncGate()
        let ownerIn = AsyncGate()
        let releaseStep1 = AsyncGate()
        let releaseOwner = AsyncGate()
        let connector = ScriptedConnector(script: (0..<4).map { _ in
            { request, model in
                let message = Self.currentMessage(in: request.instruction)
                if message.contains(running) {
                    step1.open()
                    await releaseStep1.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                if message.contains(owner) {
                    ownerIn.open()
                    await releaseOwner.wait()
                    return RawCompletion(object: warmed, model: model, stop: .complete)
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture", stepBudget: 4)
        defer { releaseStep1.open(); releaseOwner.open(); session.close() }
        let first = Task { await session.send(.init(text: running, aim: .clip(fixture.clip1))) }
        #expect(await step1.wait(upTo: .seconds(15)))
        let turnID = try #require(session.runningTurns.first { $0.requestText == running }?.id)
        #expect(await session.steer(.init(text: steer, aim: .clip(fixture.clip2))) == nil)
        let second = Task { await session.send(.init(text: owner, aim: .clip(fixture.clip2))) }
        #expect(await ownerIn.wait(upTo: .seconds(15)))
        releaseStep1.open()
        try await Task.sleep(for: .milliseconds(200))
        session.stop(turnID: turnID)
        await first.value
        releaseOwner.open()
        await second.value
        await session.waitUntilIdle()
        let quoted = session.takeRefusedRequests()
        #expect(quoted.contains { $0.request.text == steer && $0.reason == AgentChatSession.stoppedBeforeSentReason })
        let sent = await connector.requests.map { Self.currentMessage(in: $0.instruction) }
        #expect(sent.filter { $0.contains(running) }.count == 1)
    }

}
