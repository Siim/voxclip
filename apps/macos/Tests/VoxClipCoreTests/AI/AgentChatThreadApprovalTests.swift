import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Replays the shared thread-approval vector (#112): queueing and parallel work run only on a thread that needs no
/// approval, queued requests stay ordinary saved rows, and Allow resumes a turn its check stopped before the queue runs.
/// Windows replays the same cases.
@Suite(.offlineFixtures) @MainActor struct AgentChatThreadApprovalTests {
    private struct Vector: Decodable {
        struct Step: Decodable {
            let say: String
            let done: Bool
            let question: JSONValue?
            let billingAfter: String?
        }
        struct Rule: Decodable {
            let when: String
            let steps: [Step]
        }
        struct Case: Decodable {
            let name: String
            let ops: [JSONValue]
        }
        let fixture: String
        let replies: [Rule]
        let cases: [Case]
    }

    private struct ClipFixture: Decodable {
        let project: String
        let clip1: String
        let clip2: String
        let clip3: String
        let clip4: String
        func id(_ key: String) -> String? { ["clip1": clip1, "clip2": clip2, "clip3": clip3, "clip4": clip4][key] }
    }

    /// The scripted CLI: billing and availability the ops switch, and each rule's next step.
    private final class Script: Sendable {
        struct State: Sendable {
            var billing = "plan"
            var available = true
            var used: [String: Int] = [:]
            /// Each call's rule, in the order the connector got them.
            var sent: [String] = []
        }
        let state = Mutex(State())
        let rules: [Vector.Rule]
        init(rules: [Vector.Rule]) { self.rules = rules }

        /// The request without its thread history, which repeats earlier turns' messages.
        static func withoutHistory(_ instruction: String) -> String {
            guard let header = instruction.range(of: "THREAD HISTORY (data)\n") else { return instruction }
            let rest = instruction[header.upperBound...]
            let line = rest.firstIndex(of: "\n") ?? rest.endIndex
            return String(instruction[..<header.lowerBound] + rest[line...])
        }

        func reply(to instruction: String) -> (JSONValue, String?) {
            let request = Self.withoutHistory(instruction)
            guard let rule = rules.first(where: { request.contains($0.when) }) else {
                return (.object(["say": .string("Unscripted."), "calls": .array([]), "done": .bool(true)]), nil)
            }
            let index = state.withLock { s -> Int in
                let next = s.used[rule.when, default: 0]
                s.used[rule.when] = next + 1
                s.sent.append(rule.when)
                return next
            }
            let step = rule.steps[min(index, rule.steps.count - 1)]
            var object: [String: JSONValue] = ["say": .string(step.say), "calls": .array([]), "done": .bool(step.done)]
            if let question = step.question { object["question"] = question }
            return (.object(object), step.billingAfter)
        }
    }

    /// The session's sign-in reads the connector's override, which only the connector's actor can set.
    private final class Box: @unchecked Sendable { var connector: ScriptedConnector? }

    @Test func everySharedApprovalCaseReplays() async throws {
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/replays/thread-approval.json")
        let clips = try FixtureLoader.decode(ClipFixture.self, at: vector.fixture)
        #expect(vector.cases.count >= 10)
        for testCase in vector.cases {
            try await replay(testCase, rules: vector.replies, clips: clips)
        }
    }

    /// WRITABILITY3: Allow while the project can't be written holds both approval-stopped resumes, and Continue runs both.
    @Test(.timeLimit(.minutes(1))) func twoHeldApprovalResumesBothContinue() async throws {
        let hold = Gate()
        let sent = Count()
        let reading: JSONValue = .object(["say": .string("Reading."), "calls": .array([]), "done": .bool(false)])
        let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { _, model in
                let n = await sent.next()
                if n <= 2 {
                    await hold.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        })
        let clips = try FixtureLoader.decode(ClipFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(clips.project)),
                                           shared: SharedResources.locate(), connector: connector, model: "fixture")
        defer { session.close(); Task { await hold.open() } }
        let first = Task { await session.send(.init(text: "Tighten one", aim: .clip(clips.clip1))) }
        let second = Task { await session.send(.init(text: "Tighten two", aim: .clip(clips.clip2))) }
        try await waitUntil("both sent") { await connector.requests.count == 2 }
        await connector.setAuthMethod("api_key")
        await hold.open()
        _ = await first.value
        _ = await second.value
        try await waitUntil("both stopped for approval") { session.neededApproval != nil && !session.isRunning }
        let approval = try #require(session.neededApproval)
        session.writeReason = { "Missing" }
        #expect(await session.respond(to: approval, allow: true) == nil)
        session.writeReason = nil
        await session.resume()
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 4)
        #expect(session.liveTurnIDs(in: .resumable).isEmpty)
    }

    /// WRITABILITY3: pausing two resumes in their checks keeps both, and Continue runs both.
    @Test(.timeLimit(.minutes(1))) func pauseKeepsEveryResumeInPreflight() async throws {
        let hold = Gate(), preflight = Gate()
        let sent = Count()
        let phase = Mutex(false)
        let reading: JSONValue = .object(["say": .string("Reading."), "calls": .array([]), "done": .bool(false)])
        let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let connector = ScriptedConnector(script: (0..<6).map { _ in
            { _, model in
                let n = await sent.next()
                if n <= 2 {
                    await hold.wait()
                    return RawCompletion(object: reading, model: model, stop: .complete)
                }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        }, availability: {
            if phase.withLock({ $0 }) { await preflight.wait() }
            return .ready
        })
        let clips = try FixtureLoader.decode(ClipFixture.self, at: "fixtures/agent-chat/replays/parallel-clips.json")
        let session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(clips.project)),
                                           shared: SharedResources.locate(), connector: connector, model: "fixture")
        defer { session.close(); Task { await hold.open(); await preflight.open() } }
        let first = Task { await session.send(.init(text: "Tighten one", aim: .clip(clips.clip1))) }
        let second = Task { await session.send(.init(text: "Tighten two", aim: .clip(clips.clip2))) }
        try await waitUntil("both sent") { await connector.requests.count == 2 }
        await connector.setAuthMethod("api_key")
        await hold.open()
        _ = await first.value
        _ = await second.value
        try await waitUntil("both stopped for approval") { session.neededApproval != nil && !session.isRunning }
        let approval = try #require(session.neededApproval)
        phase.withLock { $0 = true }
        let allowing = Task { await session.respond(to: approval, allow: true) }
        try await waitUntil("both checking") {
            session.liveTurnIDs(in: .checking).count + session.liveTurnIDs(in: .resuming).count >= 2
        }
        _ = session.pauseForUnwritable()
        await preflight.open()
        _ = await allowing.value
        await session.waitUntilIdle()
        await session.resume()
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 4)
    }

    private actor Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
        func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    private actor Count { private(set) var value = 0; func next() -> Int { value += 1; return value } }

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await condition(), "timed out waiting for \(what)")
    }

    private func replay(_ testCase: Vector.Case, rules: [Vector.Rule], clips: ClipFixture) async throws {
        let script = Script(rules: rules)
        let box = Box()
        let connector = ScriptedConnector(script: (0..<16).map { _ in
            { request, model in
                let (reply, billing) = script.reply(to: request.instruction)
                if let billing { await box.connector?.setAuthMethod(billing == "key" ? "api_key" : "plan") }
                return RawCompletion(object: reply, model: model, stop: .complete)
            }
        }, availability: {
            script.state.withLock { $0.available } ? .ready : .unavailable(reason: "The connector is offline.")
        })
        box.connector = connector
        var session = try AgentChatSession(project: ProjectJSON.decode(FixtureLoader.data(clips.project)),
                                           shared: SharedResources.locate(), connector: connector, model: "fixture")
        let label = testCase.name
        for (index, op) in testCase.ops.enumerated() {
            let name = op[ai: "op"].aiString ?? ""
            let at = "\(label), op \(index) \(name)"
            switch name {
            case "billing":
                let key = op[ai: "value"].aiString == "key"
                await connector.setAuthMethod(key ? "api_key" : "plan")
            case "available":
                let available = op[ai: "value"] == .bool(true)
                script.state.withLock { $0.available = available }
            case "send":
                let text = op[ai: "text"].aiString ?? ""
                let clip = try #require(clips.id(op[ai: "clip"].aiString ?? ""), "\(at): unknown clip")
                let current = session
                try await bounded(at) { _ = await current.send(.init(text: text, aim: .clip(clip))) }
            case "allow":
                let approval = try #require(session.neededApproval, "\(at): nothing needs approval")
                let current = session
                try await bounded(at) {
                    await current.respond(to: approval, allow: true)
                    await current.waitUntilIdle()
                }
            case "stop":
                let text = op[ai: "text"].aiString ?? ""
                let turn = try #require(session.project.agentThread?.turns.first { $0.request.text == text }, "\(at): no \(text)")
                session.stop(turnID: turn.id)
            case "notNow":
                let approval = try #require(session.approvalBanner, "\(at): no banner")
                await session.respond(to: approval, allow: false)
            case "remove":
                let text = op[ai: "text"].aiString ?? ""
                let item = try #require(session.queuedRequests.first { $0.request.text == text }, "\(at): \(text) is not waiting")
                #expect(session.removeQueued(id: item.id), "\(at)")
            case "resume":
                let current = session
                try await bounded(at) {
                    current.resumeQueued()
                    await current.waitUntilIdle()
                }
            case "resumeTurn":
                let current = session
                try await bounded(at) {
                    await current.resume()
                    await current.waitUntilIdle()
                }
            case "reopen":
                session.close()
                let saved = AgentTurns.recoveringAfterRelaunch(try ProjectJSON.decode(ProjectJSON.encode(session.project)))
                session = try AgentChatSession(project: saved, shared: SharedResources.locate(), connector: connector, model: "fixture")
            case "expect":
                await expect(op, session: session, connector: connector, script: script, at: at)
            default:
                Issue.record("\(at): unknown op")
            }
        }
        session.close()
    }


    private func expect(_ op: JSONValue, session: AgentChatSession, connector: ScriptedConnector, script: Script, at: String) async {
        if case .bool(let banner) = op[ai: "banner"] {
            #expect((session.approvalBanner != nil) == banner, "\(at): banner")
            #expect((session.activity.approvalBanner != nil) == banner, "\(at): activity banner")
        }
        if case .bool(let waiting) = op[ai: "waiting"] {
            #expect((session.neededApproval != nil) == waiting, "\(at): waiting for approval")
            #expect((session.activity.neededApproval != nil) == waiting, "\(at): activity waiting for approval")
        }
        if case .array(let queue) = op[ai: "queue"] {
            #expect(session.queuedRequests.map(\.request.text) == queue.compactMap(\.aiString), "\(at): queue")
        }
        if case .array(let questions) = op[ai: "questions"] {
            #expect(session.openQuestions.map(\.question.text) == questions.compactMap(\.aiString), "\(at): questions")
        }
        if case .object(let back) = op[ai: "handedBack"] {
            // A request that isn't sent comes back in the quote with its reason (#112); an answer is an ordinary request.
            let reasons = ["checkFailed": AgentChatSession.checkFailedReason]
            let taken = session.takeRefusedRequests()
            #expect(taken.map(\.request.text) == [back["text"]?.aiString].compactMap { $0 }, "\(at): handed back")
            #expect(taken.map(\.reason) == [reasons[back["reason"]?.aiString ?? ""]].compactMap { $0 }, "\(at): its reason")
            #expect(!session.isRunning && session.runningTurns.isEmpty, "\(at): nothing is left running")
        }
        if let calls = op[ai: "calls"].aiInt {
            #expect(await connector.requests.count == calls, "\(at): connector calls")
        }
        if case .array(let sent) = op[ai: "sent"] {
            #expect(script.state.withLock { $0.sent } == sent.compactMap(\.aiString), "\(at): calls in order")
        }
        if case .object(let rows) = op[ai: "rows"] {
            let turns = session.project.agentThread?.turns ?? []
            for (text, expected) in rows.sorted(by: { $0.key < $1.key }) {
                let turn = turns.first { $0.request.text == text }
                guard expected != .null else {
                    #expect(turn == nil, "\(at): \(text) should be gone")
                    continue
                }
                #expect(turn?.state.rawValue == expected.aiString, "\(at): \(text) state")
            }
        }
    }

    /// Runs one op and fails, rather than hangs, when it doesn't finish within 10 seconds.
    private func bounded(_ at: String, _ work: @escaping @MainActor () async -> Void) async throws {
        final class Finished { var value = false }
        let finished = Finished()
        let task = Task { @MainActor in
            await work()
            finished.value = true
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !finished.value && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        if !finished.value {
            task.cancel()
            Issue.record("\(at) did not finish within 10 seconds")
        }
    }
}
