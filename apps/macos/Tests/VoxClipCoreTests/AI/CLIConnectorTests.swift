import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

func agentChatBenchmarkLine(_ metric: AgentChatSession.RequestMetrics, connector: ConnectorID?) -> String {
    "agent-chat-benchmark macOS connector=\(connector?.rawValue ?? "scripted") loop=\(metric.loop) elapsed_ms=\(metric.elapsedMS) replies=\(metric.replies) "
        + "input_tokens=\(metric.inputTokens ?? -1) cache_read_tokens=\(metric.cacheReadTokens ?? -1) "
        + "cache_write_tokens=\(metric.cacheWriteTokens ?? -1) output_tokens=\(metric.outputTokens ?? -1) total_tokens=\(metric.totalTokens ?? -1)"
}

@Suite("CLI connector safety and recorded outputs", .offlineFixtures)
struct CLIConnectorTests {
    @Test(arguments: [ConnectorID.claudeCode, .codex], ["step", "session"])
    func benchmarkLineNamesTheConnector(id: ConnectorID, loop: String) {
        let metric = AgentChatSession.RequestMetrics(loop: loop, elapsedMS: 1, replies: 1, inputTokens: nil, outputTokens: nil,
                                                     cacheReadTokens: nil, cacheWriteTokens: nil, inputIncludesCache: false)
        let expected = id == .codex ? "codex" : "claude-code"
        #expect(agentChatBenchmarkLine(metric, connector: id).contains(" connector=\(expected) loop=\(loop) "))
    }

    /// Claude Code replays every scenario; the Codex fake covers the shared session scenarios.
    static let liveToolCases: [(ConnectorID, String)] =
        ["", "staleRead", "noConnection", "partial", "rangeAim", "review", "aimReview", "markSteer"].map { (ConnectorID.claudeCode, $0) }
        + ["", "staleRead", "noConnection", "partial"].map { (ConnectorID.codex, $0) }

    @Test(arguments: liveToolCases)
    @MainActor func chatReplaysLiveToolsInOneTurn(id: ConnectorID, scenario: String) async throws {
        let catalog = try cliTestCatalog()
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-session.json"))
        let replay = switch scenario {
        case "rangeAim": try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-range-aim.json"))
        case "review": try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-review.json"))
        case "aimReview": try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-aim-review.json"))
        case "markSteer": try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-mark-steer.json"))
        default: scenario.isEmpty ? fixture : fixture[ai: scenario]
        }
        let calls = (replay[ai: "calls"].aiArray.isEmpty ? fixture : replay)[ai: "calls"].aiArray
        let (entered, ready) = AsyncStream<Void>.makeStream()
        let (released, proceed) = AsyncStream<Void>.makeStream()
        let process = try await harnessRunner(id, catalog: catalog) {
            guard scenario == "rangeAim" || scenario == "markSteer" else { return }
            ready.yield(())
            ready.finish()
            for await _ in released {}
        }
        // This Claude Code lists no image input, so the live session can only take a mark as text.
        if scenario == "markSteer" { await process.omit(["--input-format"]) }
        let connector = cliTestConnector(id, runner: process, catalog: catalog)
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        if let key = replay[ai: "initialAim"][ai: "recordingKey"].aiString {
            project.notes = try replay[ai: "notes"].aiArray.map { note in
                RecordingNote(id: try #require(note[ai: "id"].aiString), recordingKey: key,
                              seconds: try #require(note[ai: "seconds"].aiDouble), text: try #require(note[ai: "text"].aiString),
                              spoken: false, createdAt: Date(timeIntervalSince1970: 0))
            }
        }
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "default")
        if scenario == "markSteer" {
            session.markedFrame = { _ in LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180) }
        }
        if replay[ai: "check"].aiString != nil { session.reviewLevel = .more }
        var thoughts: [String] = []
        if scenario == "partial" {
            session.onChange = { [weak session] in
                if let thought = session?.activity.thoughtSummary { thoughts.append(thought) }
            }
        }
        if scenario == "staleRead" {
            let word = try #require(project.transcript?.words[replay[ai: "cutWordIndex"].aiInt ?? 0])
            session.onChange = { [weak session] in
                guard let session, session.activity.finishedSteps.count == replay[ai: "afterStep"].aiInt,
                      !session.project.edits.cutWordIds.contains(word.id) else { return }
                var edited = session.project
                edited.edits.cutWordIds.append(word.id)
                session.updateProject(edited)
            }
        }
        let message = try #require(replay[ai: "message"].aiString)
        let aim = scenario == "rangeAim" || scenario == "markSteer" ? try JSONDecoder().decode(AgentAim.self, from: replay[ai: "aim"].aiEncoded()) : nil
        let initialAim = replay[ai: "initialAim"].aiObject == nil ? nil : try JSONDecoder().decode(AgentAim.self, from: replay[ai: "initialAim"].aiEncoded())
        let sending = Task {
            defer { ready.finish() }
            await session.send(.init(text: message, aim: initialAim))
            if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
        }
        if let aim {
            for await _ in entered { await session.steer(.init(text: message, aim: aim)) }
            proceed.finish()
        }
        await sending.value
        if scenario == "noConnection" {
            let error = try #require((id == .codex ? fixture[ai: "codex"][ai: scenario] : replay)[ai: "error"].aiString)
            #expect(session.status == .failed(error))
            // The request was saved as queued while it waited for spending approval (K2), which normalizes the
            // file. It never ran, so no turn is left behind and the edit is untouched.
            #expect(session.project.agentThread?.turns.isEmpty ?? true)
            #expect(session.project.edits == project.edits)
            return
        }
        if scenario == "markSteer" {
            // The steer reaches the live session with its next request; without image input it carries the mark as text.
            let turns = session.project.agentThread?.turns ?? []
            #expect(session.status == .finished)
            #expect(turns.count == 2 && turns.last?.request.aim?.isSameMark(aim) == true)
            let stdin = String(decoding: await process.requests.last?.stdin ?? Data(), as: UTF8.self)
            #expect(stdin.contains("Point at what I marked.") && stdin.contains(#""kind":"mark""#) && stdin.contains(#""region":"#))
            #expect(!stdin.contains("image/jpeg"))
            return
        }
        let turn = try #require(aim == nil ? session.project.agentThread?.turns.last : session.project.agentThread?.turns.first)
        #expect(session.status == .finished)
        #expect(turn.steps.map(\.tool) == calls.compactMap { $0[ai: "tool"].aiString })
        #expect(turn.steps.map(\.ok) == calls.compactMap { $0[ai: "ok"].aiBool })
        if let aim {
            // r19 W1: a session gets its steers only at its start, so the steer accepted mid-session never moves it. Its
            // tools are checked against the range it went out with, and the steer runs after it as its own request, which
            // the steer's range bounds.
            let refusal = try #require(replay[ai: "refusal"].aiString)
            func refusalOf(_ turn: AgentTurn) throws -> String? {
                try JSONDecoder().decode(JSONValue.self, from: Data(try #require(turn.steps.last).digest.utf8))[ai: "refusal"].aiString
            }
            let turns = session.project.agentThread?.turns ?? []
            let followUp = try #require(turns.last)
            #expect(turns.count == 2)
            #expect(turn.request.aim == initialAim)
            #expect(try refusalOf(turn)?.hasPrefix("Outside what the creator pointed at") == true)
            #expect(try refusalOf(turn) != refusal)
            #expect(followUp.request.aim == aim)
            #expect(followUp.steps.map(\.ok) == calls.compactMap { $0[ai: "ok"].aiBool })
            #expect(try refusalOf(followUp) == refusal)
            #expect(turn.changes.isEmpty && followUp.changes.isEmpty)
            #expect(session.project.edits.clips.count == project.edits.clips.count)
            return
        }
        if scenario == "aimReview" {
            let refusal = try #require(replay[ai: "refusal"].aiString)
            #expect(turn.request.aim == initialAim)
            #expect(turn.steps.first?.digest.contains(refusal) == true)
            #expect(!session.project.edits.cutWordIds.contains("w17"))
            #expect(session.project.edits.cutWordIds.contains("w11"))
        }
        if let check = replay[ai: "check"].aiString {
            #expect(turn.changes.count == 1)
            let change = try #require(turn.changes.first)
            #expect(turn.reviewState(for: change) == .needsYou && change.check == check
                    && change.reviewVersion == replay[ai: "version"].aiInt)
            return
        }
        if scenario == "partial" {
            let visible = (id == .codex ? fixture[ai: "codex"] : replay)[ai: "visible"].aiArray.compactMap(\.aiString)
            #expect(!visible.isEmpty && visible.allSatisfy(thoughts.contains))
            #expect(session.activity.finishedSteps.map(\.step.labelKey) == calls.compactMap { $0[ai: "tool"].aiString })
            return
        }
        if scenario == "staleRead" {
            #expect(turn.steps.dropFirst().first?.digest.contains("the words changed") == true)
            #expect(turn.isPending)
            return
        }
        #expect(turn.links?.first?.panel == "captions")
        #expect(turn.summary == fixture[ai: "result"][ai: "say"].aiString)
        #expect(await process.generationCount == 1)
        #expect(turn.isPending)

        let standIn = LLMUsage(input: fixture[ai: "stepUsage"][ai: "input_tokens"].aiInt,
                               output: fixture[ai: "stepUsage"][ai: "output_tokens"].aiInt,
                               cacheRead: fixture[ai: "stepUsage"][ai: "cache_read_input_tokens"].aiInt,
                               cacheWrite: fixture[ai: "stepUsage"][ai: "cache_creation_input_tokens"].aiInt)
        var responses = calls.map { call in JSONValue.object(["say": .string("Working on the opening."), "done": .bool(false),
            "calls": .array([.object(["tool": call[ai: "tool"], "args": call[ai: "args"]])])]) }
        var final = try #require(fixture[ai: "result"].aiObject)
        final["calls"] = .array([])
        responses.append(.object(final))
        let step = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(script: responses.map { response in
                { _, model in .init(object: response, model: model, stop: .complete, usage: standIn) }
            }), model: "default")
        await step.send(.init(text: try #require(fixture[ai: "message"].aiString)))
        let stepped = try #require(step.project.agentThread?.turns.last)
        #expect(step.status == .finished)
        #expect(turn.steps.map(\.tool) == stepped.steps.map(\.tool))
        #expect(turn.steps.map(\.ok) == stepped.steps.map(\.ok))
        #expect(turn.summary == stepped.summary)
        #expect(turn.changes.map(\.label) == stepped.changes.map(\.label))
        #expect(session.next == step.next)
        for (chat, replay) in [(session, turn), (step, stepped)] {
            let undo = try AgentTurns.planUndo(chat.project, turnId: replay.id)
            #expect(try AgentTurns.undo(chat.project, plan: undo).edits.clips == project.edits.clips)
            let metric = try #require(chat.lastRequestMetrics)
            print(agentChatBenchmarkLine(metric, connector: metric.loop == "session" ? id : nil))
        }
        #expect(session.lastRequestMetrics?.inputTokens == 240)
        #expect(step.lastRequestMetrics?.inputTokens == (calls.count + 1) * 300)
        #expect(session.lastRequestMetrics?.cacheReadTokens == 71)
        #expect(session.lastRequestMetrics?.cacheWriteTokens == (id == .codex ? 0 : 13))
        #expect(session.lastRequestMetrics?.totalTokens == (id == .codex ? 278 : 362))
        #expect(step.lastRequestMetrics?.totalTokens == 1_900)
    }

    /// r19 W1 (AIM1, U1, Astra-W1): a steer accepted while a Claude Code session runs stays pending, since the session gets its
    /// steers only at its start. Whether the session reads the clips and asks, or is stopped while it decodes a frame, the
    /// steer is quoted, the session's row keeps the clip it went out with, and the other clip's open question stays
    /// answerable.
    @Test(.timeLimit(.minutes(5)), arguments: ["steered", "framed"])
    @MainActor func aSteerPendingInASessionNeverMovesItsRow(scenario: String) async throws {
        let catalog = try cliTestCatalog()
        let replay = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-steer-pending.json"))
        func request(_ value: JSONValue) throws -> AgentTurn.Request {
            .init(text: try #require(value[ai: "message"].aiString ?? value[ai: "text"].aiString),
                  aim: try JSONDecoder().decode(AgentAim.self, from: value[ai: "aim"].aiEncoded()))
        }
        let ask = try request(replay[ai: "ask"]), asking = try request(replay[ai: scenario]), steer = try request(replay[ai: "steer"])
        final class Generations: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let generations = Generations()
        let (entered, ready) = AsyncStream<Void>.makeStream()
        let (released, proceed) = AsyncStream<Void>.makeStream()
        let process = try await harnessRunner(.claudeCode, catalog: catalog) {
            // The asking session's own start: the steer is accepted after it has its request.
            guard generations.next() == 2 else { return }
            ready.yield(())
            ready.finish()
            for await _ in released {}
        }
        let connector = cliTestConnector(.claudeCode, runner: process, catalog: catalog)
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        // A frame read reaches its decode only with the source video on disk.
        let source = try SharedResources.locate().root.appendingPathComponent("fixtures/media/counter-1080p.mp4")
        project.media.source.absolutePath = source.path
        project.media.source.sizeBytes = Int64(try #require(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        project.media.source.contentKey = try JSONProjectStore.contentKey(for: source)
        let (decoding, decodeStarted) = AsyncStream<Void>.makeStream()
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "default",
                                           decodeFrames: { _, _ in
            decodeStarted.yield(())
            try await Task.sleep(for: .seconds(30))
            return []
        })
        await session.send(ask)
        if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
        let card = try #require(session.openQuestions.first)
        #expect(card.scope == .clip(try #require(ask.aim?.clipId)))
        let sending = Task { await session.send(asking) }
        for await _ in entered { await session.steer(steer) }
        proceed.finish()
        if scenario == "framed" {
            for await _ in decoding { break }
            session.stop()
        }
        await sending.value
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().map(\.request.text) == [steer.text])
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == asking.text })
        #expect(row.request.aim == asking.aim)
        #expect(row.state == (scenario == "framed" ? .stopped : .kept))
        #expect(session.openQuestions.contains { $0.turn == card.turn })
        #expect(!session.hasRunningRequests(in: card.scope) && !session.hasWaitingRequests(in: card.scope))
        if scenario == "steered" {
            #expect(session.openQuestions.first { $0.turn != card.turn }?.scope == .clip(try #require(asking.aim?.clipId)))
        }
    }

    #if DEBUG
    /// r19 (U5): a Claude Code request whose tool host can't start listening fails before its connector. Its failed row
    /// stays, Claude Code never runs, and after the creator switches to another agent, that agent's whole prompt leaves the
    /// failed request's text out.
    @Test(.timeLimit(.minutes(5)))
    @MainActor func aHarnessWhoseListenerCantStartNeverSendsItsTextToTheNextAgent() async throws {
        struct ListenerDidNotStart: Error {}
        actor Runs { var count = 0; func add() { count += 1 } }
        final class Choice { var current: AgentChatProvision; init(_ current: AgentChatProvision) { self.current = current } }
        let runs = Runs()
        let catalog = try cliTestCatalog()
        let process = try await harnessRunner(.claudeCode, catalog: catalog, beforeRun: { await runs.add() })
        let claude = cliTestConnector(.claudeCode, runner: process, catalog: catalog)
        let other = ScriptedConnector(id: .codex, authMethod: "plan",
                                      replies: [.object(["say": .string("Tightened."), "calls": .array([]), "done": .bool(true)])])
        let choice = Choice(.bound(AgentChatBinding(connectorID: .claudeCode, model: "default"), claude))
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), provider: { choice.current })
        session.startingToolHost = { throw ListenerDidNotStart() }
        let failedText = "Blur the logo in the corner."
        await session.send(.init(text: failedText))
        if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
        await session.waitUntilIdle()
        session.startingToolHost = nil
        #expect(await runs.count == 0)
        #expect(session.project.agentThread?.turns.first { $0.request.text == failedText }?.state == .failed)
        choice.current = .bound(AgentChatBinding(connectorID: .codex, model: "fixture"), other)
        await session.send(.init(text: "Tighten the ending."))
        let sent = try #require(await other.requests.first?.instruction)
        #expect(sent.contains("Tighten the ending."))
        #expect(!sent.contains(failedText))
        #expect(session.project.agentThread?.turns.first { $0.request.text == failedText }?.state == .failed)
        #expect(await runs.count == 0)
    }
    #endif

    /// r19 W1 (U3): a marked request whose frame is cut while its picture is taken goes out as its clip. When Claude Code then
    /// can't reach VoxClip's tools, the failed row keeps the hand edit logged on it and says the clip it went out with, not
    /// the mark its first checkpoint held.
    @Test(.timeLimit(.minutes(5)))
    @MainActor func aSessionThatCantReachItsToolsSavesTheClipItWentOutWith() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Mark: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let mark = try JSONDecoder().decode(Mark.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-session.json"))
        let message = try #require(fixture[ai: "noConnection"][ai: "message"].aiString)
        let error = try #require(fixture[ai: "noConnection"][ai: "error"].aiString)
        let catalog = try cliTestCatalog()
        let process = try await harnessRunner(.claudeCode, catalog: catalog)
        let connector = cliTestConnector(.claudeCode, runner: process, catalog: catalog)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "default")
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        }
        let sending = Task {
            await session.send(.init(text: message, aim: mark.request.aim))
            if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
        }
        for await _ in framing { break }
        // The marked word is cut while the picture is taken, and the edit is logged on the running row.
        var edited = session.project
        let clip = try #require(edited.edits.clips.firstIndex { $0.id == mark.cut.clipId })
        edited.edits.clips[clip].startWordId = mark.cut.startWordId
        let running = try #require(edited.agentThread?.turns.firstIndex { $0.state == .running })
        edited.agentThread?.turns[running].events.append(.init(kind: .hand, undoName: "Cut word", target: "Clip 1", at: Date()))
        session.updateProject(edited)
        finishFrame.yield(())
        await sending.value
        await session.waitUntilIdle()
        #expect(session.status == .failed(error))
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == message })
        #expect(row.state == .failed)
        #expect(row.request.aim == .clip(mark.cut.clipId))
        #expect(row.events.map(\.undoName) == ["Cut word"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [ConnectorID.claudeCode, .codex])
    @MainActor func stopCancelsLiveProcess(id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let shared = try SharedResources.locate()
        let process = try await harnessRunner(id, catalog: catalog)
        let connector = cliTestConnector(id, runner: process, catalog: catalog)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: shared, connector: connector, model: "default")
        let sending = Task {
            await session.send(.init(text: "Stop the fixture."))
            if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
        }
        // A hosted 3-core runner can take well over 5 s to start the fake CLI under a full parallel run. Only the wait for
        // its first thought is long; the stop itself must still land within 1.5 s.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while session.activity.thoughtSummary.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!session.activity.thoughtSummary.isEmpty)
        let stoppedAt = ContinuousClock.now
        session.stop()
        await sending.value
        #expect(stoppedAt.duration(to: .now) < .milliseconds(1500))
        #expect(session.status == .stopped)
        #expect(session.project.agentThread?.turns.last?.state == .stopped)
    }

    @Test(arguments: ["error", "network", "timeout", "modelUnavailable", "revision"]) @MainActor func codexRetainsThePendingCut(scenario: String) async throws {
        let catalog = try cliTestCatalog()
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-session.json"))
        let replay = fixture[ai: "codex"][ai: scenario]
        let process = try await harnessRunner(.codex, catalog: catalog, timeoutExitCode: replay[ai: "exitCode"].aiInt)
        let connector = cliTestConnector(.codex, runner: process, catalog: catalog)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "default")
        let first = scenario == "revision" ? fixture : replay
        await session.send(.init(text: try #require(first[ai: "message"].aiString)))
        if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
        let original = try #require(session.project.agentThread?.turns.last)
        let clip = try #require(session.project.edits.clips.first { $0.title == "Opening cut" })
        #expect(original.isPending)
        if scenario != "revision" {
            let expected: AgentChatSession.Status = switch scenario {
            case "modelUnavailable": .modelUnavailable("default")
            case "network", "timeout": .failed(try #require(fixture[ai: "codex"][ai: "interruptedProposalStatus"].aiString))
            default: .failed("The chat step failed. The project and paid output are intact.")
            }
            #expect(session.status == expected)
            #expect(original.steps.count == replay[ai: "afterCalls"].aiInt)
            #expect(await process.generationCount == 1)
            return
        }
        var workers: [AgentChatActivity.Worker] = []
        session.onChange = { [weak session] in workers += session?.activity.workers ?? [] }
        await session.send(.init(text: try #require(replay[ai: "message"].aiString)))
        let thread = try #require(session.project.agentThread)
        let revised = try #require(session.project.edits.clips.first { $0.id == clip.id })
        let wordIndex = try #require(replay[ai: "startWord"].aiInt)
        #expect(session.status == .finished)
        #expect(thread.turns.last?.summary == replay[ai: "say"].aiString)
        #expect(thread.turns.filter(\.isPending).map(\.id) == [original.id])
        #expect(revised.startWordId == project.transcript?.words[wordIndex].id)
        #expect(workers.contains { $0.state == .applying })
        #expect(await process.generationCount == 2)
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    @MainActor func parallelClipsRunTwoLiveMCPHarnessSessionsConcurrently(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/parallel-clips.json"))
        let live = fixture[ai: "liveHarness"]
        let clip1 = try #require(fixture[ai: "clip1"].aiString)
        let clip2 = try #require(fixture[ai: "clip2"].aiString)
        let project = try ProjectJSON.decode(FixtureLoader.data(try #require(fixture[ai: "project"].aiString)))
        let barrierDir = FileManager.default.temporaryDirectory.appending(path: "voxclip-mcp-barrier-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: barrierDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: barrierDir) }

        let process = try await harnessRunner(id, catalog: catalog, extraEnvironment: ["VOXCLIP_PARALLEL_BARRIER_DIR": barrierDir.path])
        let connector = cliTestConnector(id, runner: process, catalog: catalog)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "default")

        let msg1 = try #require(live[ai: "clip1Message"].aiString)
        let msg2 = try #require(live[ai: "clip2Message"].aiString)
        let first = Task { await session.send(.init(text: msg1, aim: .clip(clip1))) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !session.isRunning, case .idle = session.status, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await session.send(.init(text: msg2, aim: .clip(clip2)))
        await first.value
        if case .approvalRequired(let approval) = session.status {
            await session.respond(to: approval, allow: true)
        }
        await session.waitUntilIdle()

        #expect(await process.generationCount == 2)
        let ready1 = barrierDir.appending(path: "clip1.ready")
        let ready2 = barrierDir.appending(path: "clip2.ready")
        #expect(FileManager.default.fileExists(atPath: ready1.path))
        #expect(FileManager.default.fileExists(atPath: ready2.path))
        #expect(try String(contentsOf: ready1, encoding: .utf8) != String(contentsOf: ready2, encoding: .utf8))

        let turns = try #require(session.project.agentThread?.turns)
        #expect(turns.count == 2)
        #expect(turns.allSatisfy { $0.state == .pending })
        #expect(session.project.clipControls.first { $0.clipId == clip1 }?.speed == 1.2)
        #expect(session.project.clipControls.first { $0.clipId == clip2 } != nil)
    }

    static func revisionScopeConnector() async throws -> any LLMConnector {
        let catalog = try cliTestCatalog()
        let runner = try await Self().harnessRunner(.claudeCode, catalog: catalog)
        return cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
    }

    private func harnessRunner(_ id: ConnectorID, catalog: LLMCatalog, timeoutExitCode: Int? = nil,
                               extraEnvironment: [String: String] = [:],
                               beforeRun: @escaping @Sendable () async -> Void = {}) async throws -> CLIFakeRunner {
        let name = id == .codex ? "fake-codex.py" : "fake-claude.py"
        let executable = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/replays/\(name)")
        let process = CLIFakeRunner(id: id, catalog: catalog) { request in
            await beforeRun()
            var scripted = request
            scripted.executable = executable
            if !extraEnvironment.isEmpty {
                var env = scripted.environment
                for (key, value) in extraEnvironment { env[key] = value }
                scripted.environment = env
            }
            let result = try await FoundationProcessRunner().run(scripted)
            if timeoutExitCode == Int(result.exitCode) { throw CLIProcessTimeout(stdout: result.stdout, stderr: result.stderr) }
            return result
        }
        if id == .codex {
            let features = cliTestProvider(catalog, id)["cli"]?.testObject?["disableFeatures"]?.testStrings ?? []
            await process.setProbeResult(["features", "list"], cliTestResult(features.map { "\($0) stable true" }.joined(separator: "\n")))
        }
        return process
    }

    /// P5/Q7: a CLI session reserves its history row when it is admitted, so two clips can't claim the chat's last free row.
    @Test @MainActor func twoCLISessionsCantClaimTheSameLastFreeRow() async throws {
        let catalog = try cliTestCatalog()
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-session.json"))
        let message = try #require(fixture[ai: "message"].aiString)
        let runs = Mutex(0)
        let (released, release) = AsyncStream<Void>.makeStream()
        let process = try await harnessRunner(.claudeCode, catalog: catalog) {
            let first = runs.withLock { count -> Bool in count += 1; return count == 1 }
            // The first session holds before its first tool call while the second clip's request is admitted.
            if first { for await _ in released {} }
        }
        // A plan seat needs no approval, so neither request is saved as queued before it starts.
        await process.setProbeResult(["auth", "status", "--json"], cliTestResult(#"{"loggedIn":true,"authMethod":"claude.ai"}"#))
        let connector = cliTestConnector(.claudeCode, runner: process, catalog: catalog)
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let clips = project.edits.clips.map(\.id)
        try #require(clips.count >= 2)
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: (1...(AgentThreadWire.maxTurns - 1)).map { index in
            AgentTurn(id: "t\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Earlier request \(index)"),
                      connector: "claude-code", model: "fixture", state: .pending)
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "default")
        let sending = Task { await session.send(.init(text: message, aim: .clip(clips[0]))) }
        let deadline = ContinuousClock.now + .seconds(20)
        while runs.withLock({ $0 }) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(runs.withLock { $0 } == 1, "The first CLI session never started")

        await session.send(.init(text: "Tighten the other clip", aim: .clip(clips[1])))
        let refusedBy = ContinuousClock.now + .seconds(10)
        var refused: [AgentChatSession.RefusedRequest] = []
        while refused.isEmpty && runs.withLock({ $0 }) == 1 && ContinuousClock.now < refusedBy {
            refused += session.takeRefusedRequests()
            try await Task.sleep(for: .milliseconds(10))
        }
        release.finish()
        await sending.value
        await session.waitUntilIdle()
        refused += session.takeRefusedRequests()
        // The second request is refused with the full-chat reason before it is sent, so the app restores or quotes it.
        #expect(refused.map(\.request.text) == ["Tighten the other clip"])
        #expect(refused.map(\.reason) == [AgentChatSession.chatFullReason])
        #expect(runs.withLock { $0 } == 1)
        #expect(!(session.project.agentThread?.turns ?? []).contains { $0.request.text == "Tighten the other clip" })
    }

    /// #112: a steer sent while a CLI session runs never reaches it once the creator stops; it comes back on the composer line.
    @Test @MainActor func aStopHandsBackASteerTheCLISessionNeverGot() async throws {
        let catalog = try cliTestCatalog()
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/harness-session.json"))
        let message = try #require(fixture[ai: "message"].aiString)
        let runs = Mutex(0)
        let (released, release) = AsyncStream<Void>.makeStream()
        let process = try await harnessRunner(.claudeCode, catalog: catalog) {
            runs.withLock { $0 += 1 }
            // The session holds before its first tool call while the creator steers and then stops.
            for await _ in released {}
        }
        await process.setProbeResult(["auth", "status", "--json"], cliTestResult(#"{"loggedIn":true,"authMethod":"claude.ai"}"#))
        let connector = cliTestConnector(.claudeCode, runner: process, catalog: catalog)
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let clip = try #require(project.edits.clips.first?.id)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "default")
        let sending = Task { await session.send(.init(text: message, aim: .clip(clip))) }
        let deadline = ContinuousClock.now + .seconds(20)
        while runs.withLock({ $0 }) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(runs.withLock { $0 } == 1, "The CLI session never started")

        #expect(await session.steer(.init(text: "Keep the pause", aim: .clip(clip))) == nil)
        session.stop()
        release.finish()
        await sending.value
        await session.waitUntilIdle()
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == ["Keep the pause"])
        #expect(refused.map(\.reason) == [AgentChatSession.stoppedBeforeSentReason])
        #expect(runs.withLock { $0 } == 1)
    }

    @Test func cliThoughtsExcludeOutputAndRedactSecrets() {
        var codex = CLIThoughtStream(connector: .codex)
        #expect(codex.consume(Data(#"{"type":"item.completed","item":{"type":"reasoning","text":"{\"result\":1}"}}"#.utf8)) == nil)
        #expect(codex.consume(Data(#"{"type":"item.completed","item":{"type":"command_execution","text":"private arguments"}}"#.utf8)) == nil)
        #expect(codex.consume(Data(#"{"type":"item.completed","item":{"type":"unknown","text":"private text"}}"#.utf8)) == nil)
        #expect(codex.consume(Data(#"{"type":"item.updated","item":{"type":"reasoning","text":"Checking s"}}"#.utf8)) == nil)
        #expect(codex.consume(Data(#"{"type":"item.updated","item":{"type":"reasoning","text":"k-test-0000"}}"#.utf8)) == nil)
        #expect(codex.consume(Data(#"{"type":"item.completed","item":{"type":"reasoning","text":"Checking sk-test-0000"}}"#.utf8)) == "Checking [REDACTED]")
        var claude = CLIThoughtStream(connector: .claudeCode)
        #expect(claude.consume(Data(#"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"thinking","thinking":""}}}"#.utf8)) == nil)
        #expect(claude.consume(Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"thinking_delta","thinking":"Checking s"}}}"#.utf8)) == "Checking s")
        #expect(claude.consume(Data(#"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"thinking_delta","thinking":"k-test-0000"}}}"#.utf8)) == "Checking [REDACTED]")
        #expect(claude.consume(Data(#"{"type":"stream_event","event":{"type":"content_block_stop","index":1}}"#.utf8)) == nil)
        #expect(claude.consume(Data(#"{"type":"assistant","message":{"content":[{"type":"tool_use","input":{"arg":"private arguments"}},{"type":"unknown","thinking":"private text"}]}}"#.utf8)) == nil)
        #expect(claude.consume(Data(#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Checking sk-test-0000"}]}}"#.utf8)) == "Checking [REDACTED]")
    }

    @Test(arguments: ["later/codex", ".codex/packages/app-server-daemon/releases/0.171.0-arm64/bin/codex"])
    func codexChoosesTheNewestCompatibleInstallation(_ newerPath: String) async throws {
        let directory = try CLITestDirectory()
        let older = try installCodexFixture(in: directory, path: "path/codex", version: "0.164.0")
        let newer = try installCodexFixture(in: directory, path: newerPath, version: "0.171.0")
        let broken = try installCodexFixture(in: directory, path: "other/codex", version: "0.172.0", compatible: false)
        let onPath = newerPath.hasPrefix("later/") ? [older, broken, newer] : [older, broken]
        let path = onPath.map { $0.deletingLastPathComponent().path }.joined(separator: ":")
        let connector = CLIConnector(id: .codex, catalog: try isolatedCodexCatalog(), log: CLITestLog(),
            environment: ["HOME": directory.url.path, "PATH": path], temporaryDirectory: directory.url, loginShellPATH: path)
        let detected = try await connector.detection(refresh: true)
        #expect(detected.executable == newer)
        #expect(detected.version == "0.171.0")
        #expect(detected.newerInstallation == nil)

        let pinned = CLIConnector(id: .codex, catalog: try isolatedCodexCatalog(), log: CLITestLog(), executable: older,
            environment: ["HOME": directory.url.path, "PATH": path], temporaryDirectory: directory.url, loginShellPATH: path)
        let pinnedDetection = try await pinned.installation()
        #expect(pinnedDetection.executable == older)
        #expect(pinnedDetection.newerInstallation?.executable == newer)
        #expect(pinnedDetection.newerInstallation?.version == "0.171.0")
    }

    @Test(arguments: [true, false])
    func missingSavedCodexModelFallsBackWithoutSendingToItAgain(_ fallbackWorks: Bool) async throws {
        let catalog = try cliTestCatalog()
        let processes = CLIFakeRunner(id: .codex, catalog: catalog) { request in
            if request.arguments.contains("missing-model") || (!fallbackWorks && request.arguments.contains("gpt-5.6-terra")) {
                return cliTestResult(#"{"type":"turn.failed","error":{"message":"model_not_found"}}"#, exit: 1)
            }
            return cliTestResult(cliCodexSuccess)
        }
        let connector = cliTestConnector(.codex, runner: processes, catalog: catalog)
        let runner = LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: CLITestLog())
        await #expect(throws: LLMError.modelNotFound("missing-model")) {
            try await runner.test(on: connector, model: "missing-model")
        }
        var request = cliTestRequest()
        request.feature = .clipFinder
        for _ in 0..<2 {
            if fallbackWorks {
                let answer = try await runner.run(request, on: connector, model: "missing-model")
                #expect(answer.usedFallback)
                #expect(answer.model == "gpt-5.6-terra")
            } else {
                await #expect(throws: LLMError.modelNotFound("gpt-5.6-terra")) {
                    try await runner.run(request, on: connector, model: "missing-model")
                }
            }
        }
        let generation = await processes.requests.filter { $0.arguments.first == "exec" && !$0.arguments.contains("--help") }
        #expect(generation.filter { $0.arguments.contains("missing-model") }.count == 2)
        #expect(generation.filter { $0.arguments.contains("gpt-5.6-terra") }.count == (fallbackWorks ? 2 : 1))
    }

    @Test func codexDoesNotRedirectARejectedTransientFallback() async throws {
        let catalog = try cliTestCatalog()
        let processes = CLIFakeRunner(id: .codex, catalog: catalog) { request in
            if request.arguments.contains("gpt-5.6-terra") {
                return cliTestResult(#"{"type":"turn.failed","error":{"message":"model_not_found"}}"#, exit: 1)
            }
            if request.arguments.contains("gpt-5.6-luna") { return cliTestResult(cliCodexSuccess) }
            return cliTestResult(#"{"type":"turn.failed","error":{"message":"overloaded"}}"#, exit: 1)
        }
        let connector = cliTestConnector(.codex, runner: processes, catalog: catalog)
        let runner = LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: CLITestLog())
        var request = cliTestRequest()
        request.feature = .clipFinder
        await #expect(throws: LLMError.modelNotFound("gpt-5.6-terra")) {
            try await runner.run(request, on: connector, model: "busy-model")
        }
        #expect(await processes.generationCount == 2)
    }

    @Test func shorterFeedbackReachesOnlyTheApprovedStubCLI() async throws {
        let shared = SharedResources(root: try FixtureLoader.sharedRoot())
        let catalog = try LLMCatalog(shared: shared)
        let process = CLIFakeRunner(id: .claudeCode, catalog: catalog) { request in
            let prompt = String(decoding: request.stdin, as: UTF8.self)
            #expect(prompt.contains("SHORTER WORDING FEEDBACK"))
            #expect(prompt.contains("Original words: and let's go."))
            #expect(prompt.contains("Say it in fewer words; keep the other changes as they are."))
            return cliTestResult(#"{"type":"result","is_error":false,"structured_output":{"rewrite":"Let's go."}}"#)
        }
        let connector = cliTestConnector(.claudeCode, runner: process, catalog: catalog)
        let service = VoiceRewriteService(shared: shared)
        let feedback = "SHORTER WORDING FEEDBACK:\nOriginal words: and let's go.\nSay it in fewer words; keep the other changes as they are."
        let input = VoiceRewriteRequest(id: UUID(), scope: .passage,
            sourceWords: [TimedWord(id: "w1", text: "and let's go.", start: 0, end: 1.1)], instruction: "Keep my tone.",
            language: "en", targetSeconds: 1.1, minChars: 1, maxChars: 30, feedback: feedback)
        let quote = try await service.prepare(input, connector: .claudeCode, model: "default")
        await #expect(throws: (any Error).self) {
            _ = try await service.propose(input, connector: connector, model: "default",
                authorization: VoiceRewriteAuthorization(quote: quote, approved: false))
        }
        #expect(await process.generationCount == 0)
        let fresh = try await service.prepare(input, connector: .claudeCode, model: "default")
        _ = try await service.propose(input, connector: connector, model: "default",
            authorization: VoiceRewriteAuthorization(quote: fresh, approved: true))
        #expect(await process.generationCount == 1)
    }
    @Test(arguments: [ConnectorID.claudeCode, .codex], [
        "API Error: Connection refused (ECONNREFUSED)", "ENETUNREACH", "EHOSTUNREACH",
        "Connection refused", "connect ETIMEDOUT", "getaddrinfo ENOTFOUND", "fetch failed",
        "error sending request for url", "dns error", "failed to lookup address information",
        "No route to host", "Network is unreachable", "os error 61", "os error 65", "tcp connect error",
    ])
    func cliNetworkFailuresHaveActionableClassification(_ id: ConnectorID, _ marker: String) async throws {
        let catalog = try cliTestCatalog()
        let process = CLIFakeRunner(id: id, catalog: catalog) { _ in
            // CLIs may exit with only stderr, before any structured result.
            ProcessResult(exitCode: 1, stdout: Data(), stderr: Data((id == .codex ? "request to https://proxy.invalid failed: \(marker)" : marker).lowercased().utf8))
        }
        let connector = cliTestConnector(id, runner: process, catalog: catalog)
        do {
            _ = try await connector.send(cliTestRequest(), model: "default")
            Issue.record("Expected a CLI network failure")
        } catch let error as LLMError {
            #expect(error.caseName == "cliNetworkUnreachable")
            #expect(error.code == .offline)
        }
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], [false, true])
    func networkEnvelopesAndTimeoutsKeepPrecedenceAndRedactDetails(_ id: ConnectorID, _ timeout: Bool) async throws {
        let catalog = try cliTestCatalog()
        let rows: [(String, String)] = [
            ("ECONNREFUSED private-network-secret " + String(repeating: "x", count: 240) + "\nsecond line", "cliNetworkUnreachable"),
            ("fetch failed private-network-secret\nsecond line", "cliNetworkUnreachable"),
            ("Not logged in ECONNREFUSED", "cliSignedOut"),
            ("usage limit ECONNREFUSED", "planLimit"),
            ("overloaded ECONNREFUSED", "overloaded"),
        ]
        for (message, expected) in rows {
            let process = CLIFakeRunner(id: id, catalog: catalog) { request in
                #expect(request.cliCapturesTimeoutOutput)
                if timeout { throw CLIProcessTimeout(stdout: Data(), stderr: Data(message.utf8)) }
                let value: JSONValue = id == .claudeCode
                    ? .object(["type": .string("result"), "is_error": .bool(true), "result": .string(message)])
                    : .object(["type": .string("turn.failed"), "error": .object(["message": .string(message)])])
                return ProcessResult(exitCode: 1, stdout: try JSONEncoder().encode(value), stderr: Data())
            }
            let log = CLITestLog()
            await log.register(secret: "private-network-secret")
            let connector = CLIConnector(id: id, runner: process, catalog: catalog, log: log,
                executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
            do {
                _ = try await connector.send(cliTestRequest(), model: "default")
                Issue.record("Expected failure")
            } catch let error as LLMError {
                #expect(error.caseName == expected)
                if case .cliNetworkUnreachable(let detail) = error {
                    #expect(detail.count <= 200 && !detail.contains("\n"))
                    #expect(detail.contains("[REDACTED]") && !detail.contains("private-network-secret"))
                    #expect(!detail.contains("second line"))
                }
            }
            #expect(await log.entries.allSatisfy { !$0.message.contains("private-network-secret") })
        }
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func partialStdoutTimeoutUsesOnlyTransportMessages(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let reconnect = "Reconnecting... 1/5 (error sending request for url (http://proxy.invalid): Connection refused)"
        let cases: [(String, LLMError)] = [
            ("fetch failed", .timeout),
            (#"{"type":"thread.started","thread_id":"00000429-0401-0000-0000-000000000000"}"# + "\n" +
             #"{"type":"item.completed","item":{"id":"429","type":"agent_message","text":"fetch failed"}}"# + "\n" +
             #"{"type":"turn.completed","usage":{"input_tokens":4291,"output_tokens":401}}"#, .timeout),
            (String(decoding: try JSONEncoder().encode(JSONValue.object(["type": .string("error"), "message": .string(reconnect)])), as: UTF8.self),
             id == .codex ? .cliNetworkUnreachable(detail: reconnect) : .timeout),
            (#"{"type":"turn.failed","error":{"message":"tcp connect error: Connection refused"},"id":"429"}"#,
             id == .codex ? .cliNetworkUnreachable(detail: "tcp connect error: Connection refused") : .timeout),
            (#"{"type":"result","is_error":false,"result":"fetch failed 401 429"}"#, .timeout),
        ]
        for (output, expected) in cases {
            let process = CLIFakeRunner(id: id, catalog: catalog) { _ in
                throw CLIProcessTimeout(stdout: Data(output.utf8), stderr: Data())
            }
            let connector = cliTestConnector(id, runner: process, catalog: catalog)
            await #expect(throws: expected) { try await connector.send(cliTestRequest(), model: "default") }
        }
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func stderrClassificationUsesOnlySelectedLine(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let rows: [(String, LLMError)] = [
            ("CLI usage information\nHelp: use /login for 529 troubleshooting\nECONNREFUSED", .cliNetworkUnreachable(detail: "ECONNREFUSED")),
            ("Deprecation warning\nECONNREFUSED", .cliNetworkUnreachable(detail: "ECONNREFUSED")),
            ("Not logged in\nECONNREFUSED", .cliSignedOut),
            ("overloaded\nECONNREFUSED", .overloaded),
            ("A harmless warning\nNot logged in", .cliFailed("A harmless warning")),
            ("tcp connect error: http://proxy-user:proxy-pass@proxy.invalid:8080", .cliNetworkUnreachable(detail: "tcp connect error: http://***@proxy.invalid:8080")),
        ]
        for (stderr, expected) in rows {
            let process = CLIFakeRunner(id: id, catalog: catalog) { _ in
                ProcessResult(exitCode: 1, stdout: Data("malformed envelope".utf8), stderr: Data(stderr.utf8))
            }
            let connector = cliTestConnector(id, runner: process, catalog: catalog)
            await #expect(throws: expected) { try await connector.send(cliTestRequest(), model: "default") }
        }
    }

    @Test func successfulClaudeTextNeverClassifiesNonzeroExit() async throws {
        let catalog = try cliTestCatalog()
        for (stderr, expected) in [("ECONNREFUSED", LLMError.cliNetworkUnreachable(detail: "ECONNREFUSED")),
                                   ("wrapper exited", .cliFailed("wrapper exited")), ("Not logged in", .cliSignedOut)] {
            let process = CLIFakeRunner(id: .claudeCode, catalog: catalog) { _ in
                ProcessResult(exitCode: 1, stdout: Data(#"{"type":"result","is_error":false,"result":"Not logged in, 429, fetch failed","api_error_status":529}"#.utf8), stderr: Data(stderr.utf8))
            }
            let connector = cliTestConnector(.claudeCode, runner: process, catalog: catalog)
            await #expect(throws: expected) { try await connector.send(cliTestRequest(), model: "default") }
        }
    }

    @Test func networkMarkerCatalogAndDefaultsMatchForBothCLIs() async throws {
        var document = try #require(cliTestCatalog().document.aiObject)
        var providers = try #require(document["connectors"]?.aiArray)
        for index in providers.indices {
            guard var fields = providers[index].aiObject, var cli = fields["cli"]?.aiObject,
                  let id = ConnectorID(rawValue: fields["id"]?.aiString ?? ""), id == .claudeCode || id == .codex else { continue }
            #expect(cli["networkErrorMarkers"]?.aiArray.compactMap(\.aiString) == CLIConnector.defaultNetworkErrorMarkers)
            cli.removeValue(forKey: "networkErrorMarkers")
            fields["cli"] = .object(cli)
            providers[index] = .object(fields)
            document["connectors"] = .array(providers)
            let catalog = LLMCatalog(document: .object(document))
            let process = CLIFakeRunner(id: id, catalog: catalog) { _ in
                ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("fetch failed".utf8))
            }
            let connector = cliTestConnector(id, runner: process, catalog: catalog)
            await #expect(throws: LLMError.cliNetworkUnreachable(detail: "fetch failed")) {
                try await connector.send(cliTestRequest(), model: "default")
            }
        }
    }

    @Test(arguments: ["Logged in using an API key", "Logged in using ChatGPT", "Logged in with an unknown method"])
    func detectedCodexBillingMethodNeverDefaultsToPlan(_ text: String) async throws {
        let catalog = try cliTestCatalog()
        let process = CLIFakeRunner(id: .codex, catalog: catalog)
        await process.setProbeResult(["login", "status"], cliTestResult(text))
        let connector = cliTestConnector(.codex, runner: process, catalog: catalog)
        #expect(await connector.knownCLIAuthMethod() == nil)
        #expect(await connector.status() == .ready)
        let expected: String? = text.contains("API key") ? "api_key" : text.contains("ChatGPT") ? "chatgpt" : nil
        #expect(await connector.knownCLIAuthMethod() == expected)
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func cancellationDuringPreflightIsCancelledNotProviderFailure(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let process = CLIBlockedPreflightRunner()
        let log = CLITestLog()
        let connector = CLIConnector(id: id, runner: process, catalog: catalog, log: log,
            executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
        let task = Task { try await LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: log).test(on: connector, model: "default") }
        defer { task.cancel() }
        for _ in 0..<200 {
            if await process.started { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await process.started)
        task.cancel()
        await #expect(throws: LLMError.cancelled) { try await task.value }
        let entries = await log.entries
        #expect(entries.count == 1)
        #expect(entries.allSatisfy { $0.level == .info && $0.message.contains("code=cancelled") })
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func statusCachesDetectionAndSendConsumesAuthPreflight(_ id: ConnectorID) async throws {
        let catalog = try isolatedCodexCatalog()
        let process = CLIFakeRunner(id: id, catalog: catalog)
        let connector = cliTestConnector(id, runner: process, catalog: catalog)
        for _ in 0..<2 {
            #expect(await connector.status() == .ready)
            _ = try await connector.send(cliTestRequest(), model: "default")
        }
        let requests = await process.requests
        #expect(await process.versionCount == 1)
        #expect(requests.filter { $0.arguments.contains("--help") }.count == 1)
        #expect(requests.filter { $0.arguments == (id == .codex ? ["login", "status"] : ["auth", "status", "--json"]) }.count == 2)
        _ = try await connector.detection(refresh: true)
        #expect(await process.versionCount == 2)
    }

    @Test func generationMetadataIsRedactedWithoutPromptOrReply() async throws {
        let catalog = try cliTestCatalog()
        let log = CLITestLog()
        await log.register(secret: "private-model-marker")
        let process = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        let connector = CLIConnector(id: .claudeCode, runner: process, catalog: catalog, log: log,
            executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
        var request = cliTestRequest()
        request.system = "DO_NOT_LOG_SYSTEM"
        request.cachedBlock = "DO_NOT_LOG_TRANSCRIPT"
        request.tag = "private-model-marker\nprivate tag"
        _ = try await connector.send(request, model: "private-model-marker")
        let entries = await log.entries
        #expect(entries.count == 1)
        let message = try #require(entries.first?.message)
        #expect(message.contains("llm connector=claude-code") && message.contains("attempt=1 status=0") && message.contains(" ms="))
        #expect(message.contains("[REDACTED]"))
        #expect(!message.contains("private-model-marker") && !message.contains("DO_NOT_LOG") && !message.contains("structured_output") && !message.contains("\n"))
    }

    /// Review 5, cause 7 (finding 8): a request with the scene tools goes out only when the sign-in found at send time is a
    /// plan. An OK for ordinary chat on a key doesn't cover it: nothing runs, and the same request without the tools does.
    @Test func sceneToolsGoOutOnlyOnAPlanFoundAtSendTime() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        let directory = try CLITestDirectory()
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog, directory: directory.url)
        var request = cliTestRequest()
        request.feature = .agentChat
        request.agentChatKeyApproved = true
        request.harnessConnection = HarnessConnection(url: URL(string: "http://127.0.0.1:9/mcp")!, secret: "secret", scenes: true)
        await #expect(throws: AgentScenes.NeedsPlan.self) { _ = try await connector.send(request, model: "haiku") }
        #expect(await runner.generationCount == 0)
        request.harnessConnection?.scenes = false
        _ = try? await connector.send(request, model: "haiku")
        #expect(await runner.generationCount == 1)
    }

    @Test func claudeExactArgumentsAndPrivateWorkspace() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        let directory = try CLITestDirectory()
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog, directory: directory.url)
        var request = cliTestRequest()
        request.system = "JSON only. \"quoted\" \\ path\nTere 世界; $(touch do-not-create)"
        request.cachedBlock = "transcript with 'quotes'"
        let completion = try await connector.send(request, model: "haiku")
        #expect(completion.object == .object(["ok": .bool(true)]))
        let requests = await runner.requests
        let generation = try #require(requests.first { $0.arguments.first == "-p" })
        #expect(generation.arguments == [
            "-p", "--output-format", "json", "--json-schema", "{\"type\":\"object\",\"required\":[\"ok\"],\"properties\":{\"ok\":{\"type\":\"boolean\"}}}",
            "--system-prompt", request.system, "--tools", "", "--no-session-persistence", "--model", "haiku",
            "--fallback-model", "sonnet", "--effort", "low", "--safe-mode", "--strict-mcp-config", "--disable-slash-commands",
        ])
        #expect(generation.stdin == Data("transcript with 'quotes'\n\nReply with {\"ok\":true}".utf8))
        #expect(generation.timeout == request.timeout)
        for process in requests {
            #expect(process.environment == ["PATH": "/test/login/path", "VOXCLIP_TEST_SENTINEL": "inherited"])
            #expect(!FileManager.default.fileExists(atPath: process.workingDirectory.deletingLastPathComponent().path))
        }
        #expect(await runner.allWorkspacesWereEmpty)
        #expect(await runner.allWorkspacesWerePrivate)
    }

    @Test(arguments: ["voice-rewrite", "patch-rewrite"])
    func voiceRewriteNamesNoFallbackModel(_ tag: String) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        var request = cliTestRequest()
        request.feature = .voiceRewrite
        request.tag = tag
        _ = try await connector.send(request, model: "haiku")
        let generation = try #require(await runner.requests.first { $0.arguments.first == "-p" })
        // ai.md §12.8: the quoted model answers or the send fails; there is no fallback.
        #expect(generation.arguments.contains("haiku") && !generation.arguments.contains("--fallback-model"))
    }

    @Test(arguments: [true, false])
    func claudeDraftRequiresTheApprovedBudgetFlag(_ supportsBudget: Bool) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, extraFlags: supportsBudget ? ["--max-budget-usd"] : [])
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        var request = cliTestRequest()
        request.claudeBudgetUSD = Decimal(string: "0.03")
        let dispatch = AgentSkillDraft.Dispatch()
        request.skillDraftDispatch = dispatch
        if supportsBudget {
            _ = try await connector.send(request, model: "haiku")
            let generation = try #require(await runner.requests.first { $0.arguments.first == "-p" })
            let budget = try #require(generation.arguments.firstIndex(of: "--max-budget-usd"))
            #expect(generation.arguments.dropFirst(budget + 1).first == "0.03")
        } else {
            await #expect(throws: LLMError.self) { _ = try await connector.send(request, model: "haiku") }
            #expect(await runner.requests.allSatisfy { $0.arguments.first != "-p" })
        }
        #expect(dispatch.wasSent == supportsBudget)
    }

    @Test func claudeDefaultAndUnsupportedOptionalFlags() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        await runner.omit(["--fallback-model", "--effort", "--strict-mcp-config", "--disable-slash-commands"])
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        _ = try await connector.send(cliTestRequest(), model: "default")
        let generation = try #require(await runner.requests.last)
        #expect(!generation.arguments.contains("--model"))
        #expect(!generation.arguments.contains("--effort"))
        #expect(!generation.arguments.contains("--fallback-model"))
        #expect(generation.arguments.last == "--safe-mode")
        let forbidden = cliTestProvider(catalog, .claudeCode)["cli"]?.testObject?["forbiddenFlags"]?.testStrings ?? []
        #expect(Set(generation.arguments).isDisjoint(with: forbidden))
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func missingRequiredFlagPreventsGeneration(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        let flag = id == .claudeCode ? "--safe-mode" : "--ignore-user-config"
        await runner.omit([flag])
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        let status = await connector.status()
        #expect(status == .cliTooOld(version: id == .claudeCode ? "2.1.309" : "0.163.0-alpha.10.2", missing: [flag]))
        #expect(await runner.generationCount == 0)
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func signedOutNeverGenerates(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        await runner.setSignedIn(false)
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        await #expect(throws: LLMError.cliSignedOut) { try await connector.send(cliTestRequest(), model: "default") }
        #expect(await runner.generationCount == 0)
        #expect(await connector.status() == .cliSignedOut)
    }

    @Test func codexPreflightIsFreshBeforeEveryGeneration() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog)
        let connector = cliTestConnector(.codex, runner: runner, catalog: catalog)
        _ = try await connector.send(cliTestRequest(), model: "default")
        await runner.setSignedIn(false)
        await #expect(throws: LLMError.cliSignedOut) { try await connector.send(cliTestRequest(), model: "default") }
        let requests = await runner.requests
        #expect(requests.filter { $0.arguments == ["--version"] }.count == 1)
        #expect(requests.filter { $0.arguments == ["login", "status"] }.count == 2)
        #expect(await runner.generationCount == 1)
        #expect(requests.filter { $0.arguments == ["login", "status"] }.allSatisfy { $0.timeout == .seconds(10) })
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func disabledCatalogEntryDoesNotSpawn(_ id: ConnectorID) async throws {
        var document = try cliTestCatalog().document.testObject ?? [:]
        document["connectors"] = .array((document["connectors"]?.testArray ?? []).map { value in
            guard var provider = value.testObject, provider["id"] == .string(id.rawValue) else { return value }
            provider["enabled"] = .bool(false)
            return .object(provider)
        })
        let catalog = LLMCatalog(document: .object(document))
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        let reason = "\(catalog.connector(id)[ai: "label"].aiString ?? id.rawValue) is not enabled."
        #expect(await connector.status() == .unavailable(reason: reason))
        await #expect(throws: LLMError.unavailable(reason: reason)) { try await connector.models(refresh: true) }
        #expect(await runner.requests.isEmpty)
    }

    @Test func loginShellPATHAndBinaryLookupAreCachedWithoutEnvironmentChanges() async throws {
        var document = try cliTestCatalog().document.testObject ?? [:]
        document["connectors"] = .array((document["connectors"]?.testArray ?? []).map { value in
            guard var provider = value.testObject, provider["id"] == .string("claude-code"),
                  var cli = provider["cli"]?.testObject else { return value }
            cli["searchPaths"] = .object(["macos": .array([])])
            provider["cli"] = .object(cli)
            return .object(provider)
        })
        let catalog = LLMCatalog(document: .object(document))
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        let inherited = ["PATH": "/minimal", "VOXCLIP_TEST_SENTINEL": "inherited", "LANG": "et_EE.UTF-8"]
        let connector = CLIConnector(id: .claudeCode, runner: runner, catalog: catalog, log: CLITestLog(), environment: inherited)
        _ = try await connector.send(cliTestRequest(), model: "default")
        _ = try await connector.send(cliTestRequest(), model: "default")
        let requests = await runner.requests
        let shell = requests.filter { $0.arguments == ["-lc", "printf %s \"$PATH\""] }
        #expect(shell.count == 1)
        #expect(shell.first?.environment == inherited)
        #expect(requests.filter { $0.arguments.first != "-lc" }.allSatisfy {
            $0.environment == ["PATH": "/simulated/login/path", "VOXCLIP_TEST_SENTINEL": "inherited", "LANG": "et_EE.UTF-8"]
        })
        #expect(requests.filter { $0.arguments.first == "-p" }.allSatisfy { $0.executable.path == "/bin/sh" })
    }

    @Test func detectionCacheTracksFileSizeAndSettingsRefresh() async throws {
        let directory = try CLITestDirectory()
        let executable = directory.url.appendingPathComponent("fake-cli")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog, executable: executable)
        _ = try await connector.send(cliTestRequest(), model: "default")
        _ = try await connector.send(cliTestRequest(), model: "default")
        #expect(await runner.versionCount == 1)
        try Data("#!/bin/sh\nexit 0\n\n".utf8).write(to: executable)
        _ = try await connector.send(cliTestRequest(), model: "default")
        #expect(await runner.versionCount == 2)
        #expect(await connector.status() == .ready)
        #expect(await runner.versionCount == 2)
        _ = try await connector.detection(refresh: true)
        #expect(await runner.versionCount == 3)
    }

    @Test func binaryReplacementInvalidatesDiscoveredModelsAndEfforts() async throws {
        let directory = try CLITestDirectory()
        let executable = directory.url.appendingPathComponent("fake-cli")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog)
        let connector = cliTestConnector(.codex, runner: runner, catalog: catalog, executable: executable)
        _ = try await connector.models(refresh: true)
        _ = try await connector.send(cliTestRequest(), model: "listed")
        #expect(await runner.requests.last?.arguments.contains("model_reasoning_effort=\"low\"") == true)
        try Data("#!/bin/sh\nexit 0\n\n".utf8).write(to: executable)
        _ = try await connector.send(cliTestRequest(), model: "listed")
        #expect(await runner.requests.last?.arguments.contains("model_reasoning_effort=\"low\"") == false)
        #expect(try await connector.models(refresh: false).allSatisfy { $0.source == .curated })
    }

    @Test func unknownOptionInvalidatesDetection() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("unknown option --safe-mode".utf8))
        })
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        await #expect(throws: LLMError.cliFailed("unknown option --safe-mode")) {
            try await connector.send(cliTestRequest(), model: "default")
        }
        await #expect(throws: LLMError.cliFailed("unknown option --safe-mode")) {
            try await connector.send(cliTestRequest(), model: "default")
        }
        #expect(await runner.versionCount == 2)
    }

    @Test func claudeRecordedEnvelopeUsageAndModel() async throws {
        let catalog = try cliTestCatalog()
        let output = #"{"type":"result","subtype":"success","is_error":false,"result":"not JSON","structured_output":{"ok":true},"stop_reason":"tool_use","terminal_reason":"completed","api_error_status":null,"modelUsage":{"claude-haiku-5-5":{"outputTokens":68},"claude-sonnet-5-5":{"outputTokens":90}},"total_cost_usd":99,"usage":{"input_tokens":2,"output_tokens":68,"cache_read_input_tokens":0,"cache_creation_input_tokens":1048}}"#
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in cliTestResult(output) })
        let completion = try await cliTestConnector(.claudeCode, runner: runner, catalog: catalog).send(cliTestRequest(), model: "haiku")
        #expect(completion.model == "claude-sonnet-5-5")
        #expect(completion.usage == LLMUsage(input: 2, output: 68, cacheRead: 0, cacheWrite: 1048))
        #expect(completion.stop == .complete)
    }

    /// `cli-replies.json` (ai.md §4.5 and §6.8): each Claude result envelope goes through the connector, then its reply is read
    /// against the case's schema. The envelope is one strict parse of up to 512 levels; the reply, up to 64.
    @Test(.enabled(if: aiSharedFixturesAvailable, aiSharedFixturesSkipReason))
    func sharedClaudeResultEnvelopes() async throws {
        let data = try Data(contentsOf: aiGoldenSharedRoot().appendingPathComponent("fixtures/llm/cli-replies.json"))
        let cases = try JSONDecoder().decode(JSONValue.self, from: data)[ai: "cases"].aiArray
        #expect(cases.count == 105)
        let catalog = try cliTestCatalog()
        for item in cases {
            let id = item[ai: "id"].aiString ?? "?"
            let input = item[ai: "input"], expected = item[ai: "expected"]
            #expect(item[ai: "kind"].aiString == "cli-reply", "\(id): kind")
            let connectorID = try #require(input[ai: "connector"].aiString.flatMap(ConnectorID.init(rawValue:)))
            let stdout = try #require(input[ai: "stdout"].aiString, "\(id): stdout")
            let stderr = input[ai: "stderr"].aiString ?? ""
            let requestedModel = try #require(input[ai: "model"].aiString)
            let runnerMode = input[ai: "mode"].aiString == "runner"
            let fallbackStdout = input[ai: "fallbackStdout"].aiString ?? stdout
            let runner = CLIFakeRunner(id: connectorID, catalog: catalog, generation: { (process: ProcessRequest) in
                let modelIndex = process.arguments.firstIndex(of: "--model")
                let generationModel = modelIndex.map { (index: Int) -> String in let next: Int = index + 1; return process.arguments[next] } ?? "default"
                let output = runnerMode && generationModel != requestedModel ? fallbackStdout : stdout
                return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data(stderr.utf8))
            })
            let connector = cliTestConnector(connectorID, runner: runner, catalog: catalog)
            if input[ai: "mode"].aiString == "app-server" {
                await runner.setProbeResult(["app-server", "--listen", "stdio://"], cliTestResult(stdout))
                let models = try await connector.models(refresh: true)
                #expect(models.map(\.id) == expected[ai: "models"].aiArray.compactMap(\.aiString), "\(id): models")
                continue
            }
            let request = LLMRequest(feature: runnerMode ? .test : .voiceRewrite, system: "Rewrite the source.", instruction: "Return the rewrite.",
                                     schemaName: "voice_rewrite_proposal", schema: input[ai: "schema"], maxOutputTokens: 512,
                                     effort: .medium, timeout: .seconds(120), tag: "cli-reply")
            var outcome = "reply"
            do {
                if runnerMode {
                    let result = try await LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: CLITestLog())
                        .run(request, on: connector, model: requestedModel)
                    #expect(result.object[ai: "rewrite"].aiString == expected[ai: "rewrite"].aiString, "\(id): rewrite")
                    #expect(result.model == expected[ai: "model"].aiString, "\(id): answering model")
                    #expect(result.usedFallback == expected[ai: "usedFallback"].aiBool, "\(id): fallback")
                } else {
                    let completion = try await connector.send(request, model: requestedModel)
                    if case .object(let expectedUsage) = expected[ai: "usage"] {
                        func count(_ key: String) -> Int? {
                            guard case .number(let number) = expectedUsage[key] else { return nil }
                            return Int(exactly: number)
                        }
                        #expect(completion.usage == LLMUsage(input: count("input"), output: count("output"),
                            cacheRead: count("cacheRead"), cacheWrite: count("cacheWrite")), "\(id): usage")
                    }
                    let parsed = try CanonicalResponseParser.validate(completion, schema: request.schema)
                    #expect(parsed.object[ai: "rewrite"].aiString == expected[ai: "rewrite"].aiString, "\(id): rewrite")
                    #expect(completion.model == expected[ai: "model"].aiString, "\(id): answering model")
                }
            } catch LLMError.cliFailed(let message) {
                if let expectedMessage = expected[ai: "message"].aiString { #expect(message == expectedMessage, "\(id): stderr") }
                outcome = "cliFailed"
            } catch LLMError.truncated {
                outcome = "truncated"
            } catch LLMError.refused(let category) {
                #expect(category == nil, "\(id): no category")
                outcome = "refused"
            } catch LLMError.invalidOutput {
                outcome = "invalidOutput"
            } catch LLMError.overloaded {
                outcome = "overloaded"
            } catch LLMError.cliSignedOut {
                outcome = "cliSignedOut"
            } catch LLMError.planLimit {
                outcome = "planLimit"
            } catch LLMError.rateLimited {
                outcome = "rateLimited"
            } catch LLMError.modelNotFound {
                outcome = "modelNotFound"
            } catch LLMError.contextTooLong {
                outcome = "contextTooLong"
            } catch LLMError.cliNetworkUnreachable {
                outcome = "cliNetworkUnreachable"
            }
            let expectedOutcome = id == "claude-overload-marker-limit-status" ? "rateLimited" : expected[ai: "error"].aiString ?? "reply"
            #expect(outcome == expectedOutcome, "\(id)")
            if runnerMode {
                let generations = await runner.requests.filter { (process: ProcessRequest) in
                    process.arguments.first == "exec" && process.arguments.contains("--json")
                }
                let models = generations.map { (process: ProcessRequest) in
                    process.arguments.firstIndex(of: "--model").map { (index: Int) -> String in let next: Int = index + 1; return process.arguments[next] } ?? "default"
                }
                #expect(models == expected[ai: "generationModels"].aiArray.compactMap(\.aiString), "\(id): attempts")
            }
        }
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func malformedSuccessfulReplyReceivesOneCorrectiveRetry(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let request = cliTestRequest()
        let runner = CLIFakeRunner(id: id, catalog: catalog, generation: { process in
            let corrected = String(decoding: process.stdin, as: UTF8.self).contains("Your previous reply was not valid JSON")
            return try cliTestTextResult(id, text: corrected ? #"{"ok":true}"# : "not JSON")
        })
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        let result = try await LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: CLITestLog())
            .run(request, on: connector, model: "default")
        #expect(result.object == .object(["ok": .bool(true)]))
        let generations = await runner.requests.filter {
            $0.arguments.first == "-p" || ($0.arguments.first == "exec" && $0.arguments.contains("--json"))
        }
        #expect(generations.count == 2)
        #expect(generations.last?.stdin == Data((request.instruction +
            "\n\nYour previous reply was not valid JSON for the required schema (not JSON). Reply with only the JSON object.").utf8))
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func malformedSuccessfulRepliesStopAfterCorrection(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: id, catalog: catalog, generation: { _ in
            try cliTestTextResult(id, text: "not JSON")
        })
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        await #expect(throws: LLMError.invalidOutput(reason: "not JSON")) {
            try await LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: CLITestLog())
                .run(cliTestRequest(), on: connector, model: "default")
        }
        #expect(await runner.generationCount == 2)
    }

    @Test(arguments: ["max_tokens", "refusal"])
    func claudeTerminalStopsNeverReceiveCorrectiveRetry(_ reason: String) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            try cliTestTextResult(.claudeCode, text: #"{"ok":"#, stop: reason)
        })
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        let expected: LLMError = reason == "max_tokens" ? .truncated : .refused(category: nil)
        await #expect(throws: expected) {
            try await LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: CLITestLog())
                .run(cliTestRequest(), on: connector, model: "default")
        }
        #expect(await runner.generationCount == 1)
    }

    @Test func processFailureMessagesAreRedactedAndBounded() async throws {
        let catalog = try cliTestCatalog()
        let logger = CLITestLog()
        let marker = "synthetic-" + UUID().uuidString
        await logger.register(secret: marker)
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            throw LLMError.cliFailed(marker + " " + String(repeating: "x", count: 300))
        })
        let connector = CLIConnector(id: .claudeCode, runner: runner, catalog: catalog, log: logger,
            executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
        do {
            _ = try await connector.send(cliTestRequest(), model: "default")
            Issue.record("Expected CLI failure")
        } catch LLMError.cliFailed(let message) {
            #expect(message == "[REDACTED] " + String(repeating: "x", count: 189))
        }
        let entries = await logger.entries
        #expect(entries.count == 1)
        #expect(entries.allSatisfy { $0.message.contains("attempt=1 status=-1") && !$0.message.contains(marker) })
    }

    @Test func cancellationDuringFinalWarningDiscardsCompletionAndCleansWorkspace() async throws {
        let catalog = try cliTestCatalog()
        let logger = CLITestLog()
        await logger.cancelWhenWritingWarning()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { process in
            try Data("untrusted file".utf8).write(to: process.workingDirectory.appendingPathComponent("unexpected"))
            return cliTestResult(cliClaudeSuccess)
        })
        let connector = CLIConnector(id: .claudeCode, runner: runner, catalog: catalog, log: logger,
            executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
        let task = Task { try await connector.send(cliTestRequest(), model: "default") }
        await #expect(throws: LLMError.cancelled) { try await task.value }
        let generation = try #require(await runner.requests.last)
        #expect(!FileManager.default.fileExists(atPath: generation.workingDirectory.deletingLastPathComponent().path))
        #expect(await logger.entries.count == 2)
    }

    @Test(arguments: [
        "```json\n{\"ok\":true}\n```",
        "Here is your reply: {\"ok\":true,\"text\":\"a } and \\\"quoted\\\" brace {\"} followed by text",
    ])
    func extractsJSONWithoutParentHelpers(_ reply: String) async throws {
        let catalog = try cliTestCatalog()
        let data = try JSONEncoder().encode(JSONValue.object(["type": .string("result"), "is_error": .bool(false), "result": .string(reply)]))
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            ProcessResult(exitCode: 0, stdout: data, stderr: Data())
        })
        let completion = try await cliTestConnector(.claudeCode, runner: runner, catalog: catalog).send(cliTestRequest(), model: "haiku")
        #expect(completion.object?.testObject?["ok"] == .bool(true))
    }

    @Test(arguments: CLIErrorVector.values)
    fileprivate func errorTaxonomy(_ vector: CLIErrorVector) async throws {
        let catalog = try cliTestCatalog()
        let output: JSONValue
        if vector.id == .claudeCode {
            output = .object(["type": .string("result"), "is_error": .bool(true), "result": .string(vector.message),
                              "api_error_status": vector.status.map { .number(Double($0)) } ?? .null])
        } else {
            output = .object(["type": .string("turn.failed"), "error": .object(["message": .string(vector.message)])])
        }
        let data = try JSONEncoder().encode(output)
        let runner = CLIFakeRunner(id: vector.id, catalog: catalog, generation: { _ in
            ProcessResult(exitCode: 1, stdout: data, stderr: Data("ignored stderr".utf8))
        })
        await #expect(throws: vector.expected) {
            try await cliTestConnector(vector.id, runner: runner, catalog: catalog).send(cliTestRequest(), model: "requested-model")
        }
    }

    @Test func stderrIsRedactedAndBoundedWithoutLoggingBodies() async throws {
        let catalog = try cliTestCatalog()
        let logger = CLITestLog()
        await logger.register(secret: "private-test-marker")
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            ProcessResult(exitCode: 1, stdout: Data("not-json".utf8),
                          stderr: Data(("private-test-marker " + String(repeating: "x", count: 300) + "\nsecond line").utf8))
        })
        let connector = CLIConnector(id: .claudeCode, runner: runner, catalog: catalog, log: logger,
                                     executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
        do {
            _ = try await connector.send(cliTestRequest(), model: "default")
            Issue.record("Expected CLI failure")
        } catch LLMError.cliFailed(let message) {
            #expect(message.count == 200)
            #expect(message.hasPrefix("[REDACTED] "))
            #expect(!message.contains("private-test-marker"))
        }
        let entries = await logger.entries
        #expect(entries.count == 1)
        #expect(entries.allSatisfy { $0.message.contains("attempt=1 status=1") && !$0.message.contains("private-test-marker") && !$0.message.contains("not-json") })
    }

    @Test func codexExactArgumentsFeaturesAndTOMLEscaping() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog)
        let connector = cliTestConnector(.codex, runner: runner, catalog: catalog)
        var request = cliTestRequest()
        request.system = "\"\\\u{8}\t\n\u{c}\r\u{0}\u{1}\u{1f}\u{7f}Tere 世界"
        let completion = try await connector.send(request, model: "default")
        #expect(completion.usage == LLMUsage(input: 12240, output: 15, cacheRead: 0, cacheWrite: nil))
        let generation = try #require(await runner.requests.last)
        let io = generation.workingDirectory.deletingLastPathComponent().appendingPathComponent("io")
        #expect(generation.arguments == [
            "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules",
            "--sandbox", "read-only", "--cd", generation.workingDirectory.path,
            "-c", "model_reasoning_effort=\"low\"", "-c", "web_search=\"disabled\"", "-c", "approval_policy=\"never\"",
            "-c", "mcp_servers={}", "-c", "developer_instructions=\"\\\"\\\\\\b\\t\\n\\f\\r\\u0000\\u0001\\u001F\\u007FTere 世界\"",
            "--disable", "shell_tool", "--disable", "browser_use",
            "--output-schema", io.appendingPathComponent("schema.json").path,
            "--output-last-message", io.appendingPathComponent("last.json").path, "-",
        ])
        #expect(await runner.schemasWereOutsideCWD)
        #expect(await runner.allWorkspacesWereEmpty)
        #expect(!FileManager.default.fileExists(atPath: io.path))
        let forbidden = cliTestProvider(catalog, .codex)["cli"]?.testObject?["forbiddenFlags"]?.testStrings ?? []
        #expect(Set(generation.arguments).isDisjoint(with: forbidden))
    }

    @Test func codexPrefersLastFileAndIgnoresReconnectingErrors() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog, generation: { request in
            let index = try #require(request.arguments.firstIndex(of: "--output-last-message"))
            try Data("{\"ok\":true,\"file\":true}".utf8).write(to: URL(fileURLWithPath: request.arguments[index + 1]))
            return cliTestResult("not JSON\n{\"type\":\"error\",\"message\":\"Reconnecting... 2/5 (401 Unauthorized)\"}\n" + cliCodexSuccess)
        })
        let completion = try await cliTestConnector(.codex, runner: runner, catalog: catalog).send(cliTestRequest(), model: "default")
        #expect(completion.object?.testObject?["file"] == .bool(true))
    }

    @Test func codexRequiresCompletedTurn() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog, generation: { _ in
            cliTestResult(#"{"type":"item.completed","item":{"type":"agent_message","text":"{\"ok\":true}"}}"#)
        })
        await #expect(throws: LLMError.cliFailed("The CLI exited without a result.")) {
            try await cliTestConnector(.codex, runner: runner, catalog: catalog).send(cliTestRequest(), model: "default")
        }
    }

    @Test func malformedClaudeStdoutClassifiesOnlySelectedStderrLine() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            ProcessResult(exitCode: 1, stdout: Data("not-json".utf8), stderr: Data("Not logged in\nignored".utf8))
        })
        await #expect(throws: LLMError.cliSignedOut) {
            try await cliTestConnector(.claudeCode, runner: runner, catalog: catalog).send(cliTestRequest(), model: "default")
        }
    }

    @Test func codexOutputFileIsCapped() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog, generation: { request in
            let index = try #require(request.arguments.firstIndex(of: "--output-last-message"))
            try Data(repeating: 65, count: 16 * 1024 * 1024 + 1)
                .write(to: URL(fileURLWithPath: request.arguments[index + 1]))
            return cliTestResult(cliCodexSuccess)
        })
        await #expect(throws: LLMError.cliFailed("CLI output exceeded its byte limit.")) {
            try await cliTestConnector(.codex, runner: runner, catalog: catalog).send(cliTestRequest(), model: "default")
        }
        let generation = try #require(await runner.requests.last)
        #expect(!FileManager.default.fileExists(atPath: generation.workingDirectory.deletingLastPathComponent().path))
    }

    @Test func codexModelCatalogAndEffortGate() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog)
        let connector = cliTestConnector(.codex, runner: runner, catalog: catalog)
        let models = try await connector.models(refresh: true)
        #expect(models.map(\.id) == ["default", "listed"])
        #expect(models.last?.source == .discovered)
        let serverRequest = try #require(await runner.requests.first { $0.arguments.first == "app-server" })
        #expect(serverRequest.arguments == ["app-server", "--listen", "stdio://"])
        #expect(serverRequest.timeout == .seconds(15))
        let messages = try String(decoding: serverRequest.stdin, as: UTF8.self).split(separator: "\n").map {
            try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }
        #expect(messages.compactMap { $0.testObject?["method"]?.testString } == ["initialize", "initialized", "model/list"])
        _ = try await connector.send(cliTestRequest(), model: "listed")
        #expect(await runner.requests.last?.arguments.contains("model_reasoning_effort=\"low\"") == true)
        _ = try await connector.send(cliTestRequest(), model: "custom")
        #expect(await runner.requests.last?.arguments.contains("model_reasoning_effort=\"low\"") == false)
        await runner.setServerFailure(true)
        #expect(try await connector.models(refresh: true) == models)
        #expect(await connector.refreshWarning?.hasPrefix("Couldn't refresh: ") == true)
        _ = try await connector.send(cliTestRequest(), model: "listed")
        #expect(await runner.requests.last?.arguments.contains("model_reasoning_effort=\"low\"") == true)
    }

    @Test func failedModelRefreshUsesCuratedAndClaudeNeverRefreshes() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog)
        await runner.setServerFailure(true)
        let connector = cliTestConnector(.codex, runner: runner, catalog: catalog)
        #expect(try await connector.models(refresh: false).allSatisfy { $0.id != "gpt-5.5" })
        #expect(try await connector.models(refresh: true).allSatisfy { $0.source == .curated })
        #expect(try await connector.models(refresh: false).allSatisfy { $0.id != "gpt-5.5" })
        #expect(catalog.connector(.codex)[ai: "fallbackOrder"].aiArray.allSatisfy { $0.aiString != "gpt-5.5" })
        let claudeRunner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        let claude = cliTestConnector(.claudeCode, runner: claudeRunner, catalog: catalog)
        #expect(try await claude.models(refresh: true).map(\.id) == ["default", "sonnet", "opus", "haiku"])
        #expect(await claudeRunner.requests.isEmpty)
    }

    @Test func warnsAndCleansWorkspaceOnFailure() async throws {
        let catalog = try cliTestCatalog()
        let logger = CLITestLog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { request in
            try Data("untrusted file".utf8).write(to: request.workingDirectory.appendingPathComponent("unexpected"))
            throw LLMError.timeout
        })
        let connector = CLIConnector(id: .claudeCode, runner: runner, catalog: catalog, log: logger,
            executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
        await #expect(throws: LLMError.timeout) { try await connector.send(cliTestRequest(), model: "default") }
        let final = try #require(await runner.requests.last)
        #expect(!FileManager.default.fileExists(atPath: final.workingDirectory.deletingLastPathComponent().path))
        let entries = await logger.entries
        #expect(entries.count == 2)
        #expect(entries.last == LogEntry(level: .warn, category: "llm", message: "warning cli-wrote-files"))
        #expect(entries.first?.message.contains("attempt=1 status=-1") == true)
    }

    @Test func outputFileSymlinkIsNeverRead() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog, generation: { request in
            let index = try #require(request.arguments.firstIndex(of: "--output-last-message"))
            try FileManager.default.createSymbolicLink(atPath: request.arguments[index + 1], withDestinationPath: "/dev/null")
            return cliTestResult(cliCodexSuccess)
        })
        await #expect(throws: LLMError.cliFailed("Unable to read CLI result file.")) {
            try await cliTestConnector(.codex, runner: runner, catalog: catalog).send(cliTestRequest(), model: "default")
        }
    }

    @Test func connectorSerializesConcurrentRunsAndCancelsWaiters() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            try await Task.sleep(for: .milliseconds(150))
            return cliTestResult(cliClaudeSuccess)
        })
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        let first = Task { try await connector.send(cliTestRequest(), model: "default") }
        for _ in 0..<100 {
            if await runner.generationCount > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let cancelled = Task { try await connector.send(cliTestRequest(), model: "default") }
        cancelled.cancel()
        await #expect(throws: LLMError.cancelled) { try await cancelled.value }
        async let second = connector.send(cliTestRequest(), model: "default")
        async let third = connector.send(cliTestRequest(), model: "default")
        _ = try await (first.value, second, third)
        #expect(await runner.maximumActive == 1)
        #expect(await runner.generationCount == 3)
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func authStatusExitTwoUsesSectionFiveCopy(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let processes = CLIFakeRunner(id: id, catalog: catalog)
        await processes.setAuthenticationExitCode(2)
        let connector = cliTestConnector(id, runner: processes, catalog: catalog)
        let cli = id == .claudeCode ? "Claude Code" : "Codex"
        let reason = "\(cli) stopped with an error: The CLI could not be started or its output could not be read."
        #expect(await connector.status() == .unavailable(reason: reason))
        #expect(LLMError.unavailable(reason: reason).userMessage(label: cli) == reason + " Your edits are saved.")
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], [LLMError.timeout, .cliFailed("private-status-marker")])
    func statusFailuresUseRedactedSectionFiveCopy(_ id: ConnectorID, failure: LLMError) async throws {
        let catalog = try cliTestCatalog()
        let processes = CLIFakeRunner(id: id, catalog: catalog)
        await processes.setAuthenticationFailure(failure)
        let log = CLITestLog()
        await log.register(secret: "private-status-marker")
        let connector = CLIConnector(id: id, runner: processes, catalog: catalog, log: log,
                                     executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
        let label = catalog.connector(id)[ai: "label"].aiString ?? id.rawValue
        let expected = LLMError.cliFailed("The CLI could not be started or its output could not be read.")
            .userMessage(label: label, cli: id == .claudeCode ? "Claude Code" : "Codex", includeEditsSaved: false) ?? ""
        #expect(await connector.status() == .unavailable(reason: expected))
        #expect(!expected.contains("private-status-marker"))
        #expect(!expected.contains("Your edits are saved."))
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], [false, true])
    func requiredAndOptionalHelpFlagsUseBothStreams(_ id: ConnectorID, stderrOnly: Bool) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        let help = catalog.connector(id)[ai: "cli"][ai: "detect"][ai: "help"]
        let flags = (help[ai: "requiredFlags"].aiArray + help[ai: "optionalFlags"].aiArray).compactMap(\.aiString)
        let split = stderrOnly ? 0 : flags.count / 2
        let reply = ProcessResult(exitCode: 0, stdout: Data(flags.prefix(split).joined(separator: " ").utf8),
                                  stderr: Data(flags.dropFirst(split).joined(separator: " ").utf8))
        await runner.setProbeResult(help[ai: "args"].aiArray.compactMap(\.aiString), reply)
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        let detection = try await connector.detection()
        #expect(detection.supportedFlags == Set(flags))
        #expect(await connector.status() == .ready)
        #expect(await runner.generationCount == 0)
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func signedOutSignalsTakePrecedenceOverExitTwo(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        await runner.setSignedIn(false)
        await runner.setAuthenticationExitCode(2)
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        #expect(await connector.status() == .cliSignedOut)
        await #expect(throws: LLMError.cliSignedOut) { try await connector.send(cliTestRequest(), model: "default") }
        #expect(await runner.generationCount == 0)
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], ["exit", "stdout", "stderr"])
    func signedOutCatalogSignalsApplyToBothCLIs(_ id: ConnectorID, signal: String) async throws {
        let catalog = try cliTestAuthCatalog(id, changes: ["signedOutExitCode": .number(7), "signedOutText": .string("catalog signed-out marker")])
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        let auth = catalog.connector(id)[ai: "cli"][ai: "detect"][ai: "auth"]
        let marker = "CATALOG SIGNED-OUT MARKER"
        let result = ProcessResult(exitCode: signal == "exit" ? 7 : 2,
            stdout: Data((signal == "stdout" ? marker : "not JSON").utf8),
            stderr: Data((signal == "stderr" ? marker : "").utf8))
        await runner.setProbeResult(auth[ai: "args"].aiArray.compactMap(\.aiString), result)
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        #expect(await connector.status() == .cliSignedOut)
        #expect(await runner.generationCount == 0)
    }

    @Test(arguments: ["not JSON", "{}", #"{"loggedIn":true}"#])
    func failedClaudeAuthWithoutSignedOutSignalUsesGenericProbeCopy(_ stdout: String) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        await runner.setProbeResult(["auth", "status", "--json"], cliTestResult(stdout, exit: 2))
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        let failure = LLMError.cliFailed("The CLI could not be started or its output could not be read.")
        await #expect(throws: failure) { try await connector.detection() }
        #expect(await connector.status() == .unavailable(reason: failure.userMessage(label: "Claude Code", includeEditsSaved: false)!))
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], [LLMError.timeout, .cliMissing, .cancelled, .cliFailed("CLI output exceeded its byte limit.")])
    func everyProbeFailureUsesGenericCopy(_ id: ConnectorID, failure: LLMError) async throws {
        let catalog = try cliTestCatalog()
        let detect = catalog.connector(id)[ai: "cli"][ai: "detect"]
        for kind in ["version", "help", "features", "auth"] where detect[ai: kind] != .null {
            let runner = CLIFakeRunner(id: id, catalog: catalog)
            await runner.setProbeFailure(detect[ai: kind][ai: "args"].aiArray.compactMap(\.aiString), failure)
            let connector = cliTestConnector(id, runner: runner, catalog: catalog)
            let expected = LLMError.cliFailed("The CLI could not be started or its output could not be read.")
            await #expect(throws: expected) { try await connector.detection() }
            #expect(await connector.status() == .unavailable(reason: expected.userMessage(label: id == .claudeCode ? "Claude Code" : "Codex", includeEditsSaved: false)!))
            #expect(await runner.generationCount == 0)
        }
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], [false, true])
    func unreadableProbeStreamsUseGenericCopy(_ id: ConnectorID, stderr: Bool) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        let result = ProcessResult(exitCode: 0, stdout: stderr ? Data("2.1.309".utf8) : Data([0xff]),
                                    stderr: stderr ? Data([0xff]) : Data())
        await runner.setProbeResult(["--version"], result)
        let connector = cliTestConnector(id, runner: runner, catalog: catalog)
        await #expect(throws: LLMError.cliFailed("The CLI could not be started or its output could not be read.")) {
            try await connector.detection()
        }
    }

    @Test func failedProbeRefreshKeepsCuratedOrCachedModelsAndWarning() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog)
        let connector = cliTestConnector(.codex, runner: runner, catalog: catalog)
        await runner.setProbeFailure(["--version"], .timeout)
        #expect(try await connector.models(refresh: true) == catalog.curatedModels(for: .codex))
        #expect(await connector.refreshWarning == "Couldn't refresh: Codex stopped with an error: The CLI could not be started or its output could not be read. Your edits are saved.")
        await runner.clearProbeOverrides()
        let cached = try await connector.models(refresh: true)
        #expect(await connector.refreshWarning == nil)
        await runner.setProbeFailure(["--version"], .cliFailed("CLI output exceeded its byte limit."))
        await #expect(throws: LLMError.cliFailed("The CLI could not be started or its output could not be read.")) {
            try await connector.detection(refresh: true)
        }
        #expect(try await connector.models(refresh: true) == cached)
        #expect(try await connector.models(refresh: false) == cached)
        #expect(await connector.refreshWarning?.hasPrefix("Couldn't refresh: Codex stopped with an error:") == true)
        await runner.clearProbeOverrides()
        #expect(try await connector.models(refresh: true) == cached)
        #expect(await connector.refreshWarning == nil)
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func incompatibleProbesAreTooOldBeforeAnyAuthOrGeneration(_ id: ConnectorID) async throws {
        let catalog = try cliTestCatalog()
        let detect = catalog.connector(id)[ai: "cli"][ai: "detect"]
        let version = id == .claudeCode ? "2.1.309" : "0.163.0-alpha.10.2"
        let versionReply = id == .claudeCode ? "2.1.309 (Claude Code)" : "codex-cli \(version)"
        let help = detect[ai: "help"]
        let helpFlags = help[ai: "requiredFlags"].aiArray.compactMap(\.aiString)
        var cases: [(String, ProcessResult, String, [String])] = [
            ("version", cliTestResult(versionReply, exit: 2), "unknown", ["version"]),
            ("version", cliTestResult("not a version"), "unknown", ["version"]),
            ("version", cliTestResult(" \n"), "unknown", ["version"]),
            ("help", cliTestResult(helpFlags.joined(separator: " "), exit: 2), version, ["help"]),
            ("help", cliTestResult(helpFlags.dropFirst().joined(separator: " ")), version, [helpFlags[0]])
        ]
        if id == .codex { cases.append(("features", cliTestResult("", exit: 2), version, ["features list"])) }
        for (kind, reply, expectedVersion, missing) in cases {
            let runner = CLIFakeRunner(id: id, catalog: catalog)
            await runner.setProbeResult(detect[ai: kind][ai: "args"].aiArray.compactMap(\.aiString), reply)
            let connector = cliTestConnector(id, runner: runner, catalog: catalog)
            let failure = LLMError.cliTooOld(version: expectedVersion, missing: missing)
            #expect(await connector.status() == .cliTooOld(version: expectedVersion, missing: missing))
            await #expect(throws: failure) { try await connector.detection() }
            if id == .codex {
                #expect(try await connector.models(refresh: true) == catalog.curatedModels(for: id))
                let copy = failure.userMessage(label: "Codex", includeEditsSaved: true)!
                #expect(await connector.refreshWarning == "Couldn't refresh: " + copy)
            }
            let authArguments = detect[ai: "auth"][ai: "args"].aiArray.compactMap(\.aiString)
            #expect(await runner.requests.allSatisfy { $0.arguments != authArguments && $0.arguments.first != "app-server" })
            #expect(await runner.generationCount == 0)
        }
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], ["", "unknown", " \n\t"])
    func unknownVersionsUseVersionlessTooOldCopy(_ id: ConnectorID, version: String) throws {
        let catalog = try cliTestCatalog()
        let label = try #require(catalog.connector(id)[ai: "label"].aiString)
        let cli = id == .claudeCode ? "Claude Code" : "Codex"
        #expect(LLMError.cliTooOld(version: version, missing: ["version"]).userMessage(label: label, includeEditsSaved: false)
                == "Your \(cli) is too old for VoxClip. Update it, then try again.")
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func missingCLICopyAndRefreshWarningIncludeCatalogInstallHint(_ id: ConnectorID) async throws {
        var document = try #require(cliTestCatalog().document.aiObject)
        document["connectors"] = .array(document["connectors"]!.aiArray.map { entry in
            guard entry[ai: "id"].aiString == id.rawValue, var fields = entry.aiObject,
                  var cli = fields["cli"]?.aiObject else { return entry }
            cli["searchPaths"] = .object(["macos": .array([])])
            fields["cli"] = .object(cli)
            return .object(fields)
        })
        let catalog = LLMCatalog(document: .object(document))
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        let lookup = catalog.connector(id)[ai: "cli"][ai: "shellLookup"][ai: "macos"].aiArray.compactMap(\.aiString)
        await runner.setProbeResult(Array(lookup.dropFirst()), cliTestResult("", exit: 1))
        let log = CLITestLog()
        let directory = try CLITestDirectory()
        let connector = CLIConnector(id: id, runner: runner, catalog: catalog, log: log, environment: [:],
                                      temporaryDirectory: directory.url, loginShellPATH: "/test")
        let label = try #require(catalog.connector(id)[ai: "label"].aiString)
        let hint = try #require(catalog.connector(id)[ai: "cli"][ai: "installHint"].aiString)
        let cli = id == .claudeCode ? "Claude Code" : "Codex"
        #expect(await connector.status() == .cliMissing)
        #expect(LLMError.cliMissing.userMessage(label: label, installHint: hint, includeEditsSaved: false) == "\(cli) isn't installed. \(hint)")
        await #expect(throws: LLMError.cliMissing) {
            try await LLMRunner(keys: CLIReviewKeys(), catalog: catalog, log: log).test(on: connector, model: "default")
        }
        #expect(await log.entries.contains { $0.message.contains(hint) })
        if id == .codex {
            #expect(try await connector.models(refresh: true) == catalog.curatedModels(for: id))
            #expect(await connector.refreshWarning == "Couldn't refresh: Codex isn't installed. \(hint) Your edits are saved.")
        }
        let workspaces = directory.url.appendingPathComponent("VoxClip/cli")
        if FileManager.default.fileExists(atPath: workspaces.path) {
            #expect(try FileManager.default.contentsOfDirectory(atPath: workspaces.path).isEmpty)
        }
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex])
    func sectionFiveUsesCatalogLabelsExceptForCLIShortNames(_ id: ConnectorID) throws {
        let catalog = try cliTestCatalog()
        let label = try #require(catalog.connector(id)[ai: "label"].aiString)
        let cli = id == .claudeCode ? "Claude Code" : "Codex"
        let hint = try #require(catalog.connector(id)[ai: "cli"][ai: "signInHint"].aiString)
        #expect(LLMError.network.userMessage(label: label, includeEditsSaved: false) == "Couldn't reach \(label). Check your internet connection.")
        #expect(LLMError.timeout.userMessage(label: label, includeEditsSaved: false) == "\(label) took too long to answer. Try again, or pick a faster model.")
        #expect(LLMError.overloaded.userMessage(label: label, includeEditsSaved: false) == "\(label) is overloaded right now. Try again shortly or pick another model.")
        #expect(LLMError.cliNetworkUnreachable(detail: "ECONNREFUSED").userMessage(label: label, includeEditsSaved: false)
            == "\(cli) couldn't reach its server from VoxClip. " + LLMError.cliNetworkRecovery)
        #expect(LLMError.cliFailed("fixture").userMessage(label: label, includeEditsSaved: false) == "\(cli) stopped with an error: fixture")
        #expect(LLMError.cliSignedOut.userMessage(label: label, signInHint: hint, includeEditsSaved: false) == "\(cli) isn't signed in. \(hint)")
        #expect(LLMError.cliTooOld(version: "1.2.3", missing: ["help"]).userMessage(label: label, includeEditsSaved: false)
                == "Your \(cli) 1.2.3 is too old for VoxClip. Update it, then try again.")
    }

    @Test(arguments: [ConnectorID.claudeCode, .codex], ["start", "timeout", "empty", "nonzero"])
    func loginShellProbeFailuresUseGenericCopy(_ id: ConnectorID, kind: String) async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: id, catalog: catalog)
        let arguments = ["-lc", "printf %s \"$PATH\""]
        if kind == "start" || kind == "timeout" {
            await runner.setProbeFailure(arguments, kind == "start" ? .cliFailed("Unable to start fixture shell") : .timeout)
        } else {
            await runner.setProbeResult(arguments, cliTestResult(kind == "empty" ? "" : "/fixture/bin", exit: kind == "nonzero" ? 2 : 0))
        }
        let connector = CLIConnector(id: id, runner: runner, catalog: catalog, log: CLITestLog(),
                                      executable: URL(fileURLWithPath: "/bin/sh"), environment: [:])
        await #expect(throws: LLMError.cliFailed("The CLI could not be started or its output could not be read.")) {
            try await connector.detection()
        }
        #expect(await runner.requests.allSatisfy { $0.arguments == arguments })
    }

    @Test func cancelledRunCleansDirectories() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog, generation: { _ in
            try await Task.sleep(for: .seconds(60))
            return cliTestResult(cliClaudeSuccess)
        })
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        let task = Task { try await connector.send(cliTestRequest(), model: "default") }
        for _ in 0..<100 {
            if await runner.generationCount > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await #expect(throws: LLMError.cancelled) { try await task.value }
        let generation = try #require(await runner.requests.last)
        #expect(!FileManager.default.fileExists(atPath: generation.workingDirectory.deletingLastPathComponent().path))
    }

    // MARK: Images (ai.md §19.3)

    @Test func bothCLIsDeclareImageSupport() async throws {
        let catalog = try cliTestCatalog()
        for id in [ConnectorID.claudeCode, .codex] {
            let connector = cliTestConnector(id, runner: CLIFakeRunner(id: id, catalog: catalog), catalog: catalog)
            #expect(await connector.supportsImages())
        }
    }

    @Test func claudeImagesGoAsOneStreamJSONUserMessage() async throws {
        let catalog = try cliTestCatalog()
        let stream = [#"{"type":"system","subtype":"init","session_id":"s"}"#,
                      #"{"type":"assistant","message":{"content":[{"type":"text","text":"{\"ok\":true}"}]}}"#,
                      cliClaudeSuccess, ""].joined(separator: "\n")
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog) { _ in cliTestResult(stream) }
        let connector = cliTestConnector(.claudeCode, runner: runner, catalog: catalog)
        var request = cliTestRequest()
        request.cachedBlock = "transcript"
        request.images = cliTestImages
        let completion = try await connector.send(request, model: "haiku")
        #expect(completion.object == .object(["ok": .bool(true)]))
        #expect(completion.usage == LLMUsage(input: 2, output: 68, cacheRead: 0, cacheWrite: 1048))
        let generation = try #require(await runner.requests.first { $0.arguments.first == "-p" })
        #expect(generation.arguments == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--json-schema", "{\"type\":\"object\",\"required\":[\"ok\"],\"properties\":{\"ok\":{\"type\":\"boolean\"}}}",
            "--system-prompt", request.system, "--tools", "", "--no-session-persistence", "--model", "haiku",
            "--fallback-model", "sonnet", "--effort", "low", "--safe-mode", "--strict-mcp-config", "--disable-slash-commands",
        ])
        let first = cliTestImages[0].data.base64EncodedString(), second = cliTestImages[1].data.base64EncodedString()
        let message = #"{"message":{"content":[{"text":"Frame 1 at 3.20 s","type":"text"},{"source":{"data":""# + first
            + #"","media_type":"image/jpeg","type":"base64"},"type":"image"},{"text":"Frame 2 at 7.45 s","type":"text"},{"source":{"data":""#
            + second + #"","media_type":"image/jpeg","type":"base64"},"type":"image"},{"text":"transcript\n\nReply with {\"ok\":true}","type":"text"}],"role":"user"},"type":"user"}"#
        #expect(String(decoding: generation.stdin, as: UTF8.self) == message + "\n")
        let forbidden = cliTestProvider(catalog, .claudeCode)["cli"]?.testObject?["forbiddenFlags"]?.testStrings ?? []
        #expect(Set(generation.arguments).isDisjoint(with: forbidden))
    }

    @Test func claudeWithoutTheStreamInputFlagsSendsTextAsBefore() async throws {
        let catalog = try cliTestCatalog()
        let plainRunner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        _ = try await cliTestConnector(.claudeCode, runner: plainRunner, catalog: catalog).send(cliTestRequest(), model: "haiku")
        let plain = try #require(await plainRunner.requests.last)
        let runner = CLIFakeRunner(id: .claudeCode, catalog: catalog)
        await runner.omit(["--input-format"])
        var request = cliTestRequest()
        request.images = cliTestImages
        _ = try await cliTestConnector(.claudeCode, runner: runner, catalog: catalog).send(request, model: "haiku")
        let generation = try #require(await runner.requests.last)
        #expect(generation.arguments == plain.arguments)
        #expect(generation.stdin == plain.stdin)
        #expect(!plain.arguments.contains("--verbose") && !plain.arguments.contains("--input-format"))
    }

    @Test func codexAttachesImageFilesFromItsPrivateFolder() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog) { request in
            let index = try #require(request.arguments.firstIndex(of: "--image"))
            for (offset, image) in cliTestImages.enumerated() {
                let path = request.arguments[index + 1 + offset]
                #expect(FileManager.default.contents(atPath: path) == image.data)
                #expect(!path.hasPrefix(request.workingDirectory.path + "/"))
            }
            return cliTestResult(cliCodexSuccess)
        }
        let connector = cliTestConnector(.codex, runner: runner, catalog: catalog)
        var request = cliTestRequest()
        request.images = cliTestImages
        let completion = try await connector.send(request, model: "default")
        #expect(completion.object == .object(["ok": .bool(true)]))
        let generation = try #require(await runner.requests.last)
        let io = generation.workingDirectory.deletingLastPathComponent().appendingPathComponent("io")
        #expect(generation.arguments == [
            "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules",
            "--sandbox", "read-only", "--cd", generation.workingDirectory.path,
            "-c", "model_reasoning_effort=\"low\"", "-c", "web_search=\"disabled\"", "-c", "approval_policy=\"never\"",
            "-c", "mcp_servers={}", "-c", "developer_instructions=\"You are a JSON API.\"",
            "--disable", "shell_tool", "--disable", "browser_use",
            "--image", io.appendingPathComponent("frame-01.jpg").path, io.appendingPathComponent("frame-02.jpg").path,
            "--output-schema", io.appendingPathComponent("schema.json").path,
            "--output-last-message", io.appendingPathComponent("last.json").path, "-",
        ])
        #expect(String(decoding: generation.stdin, as: UTF8.self) ==
            "The attached images, in order:\nImage 1: Frame 1 at 3.20 s\nImage 2: Frame 2 at 7.45 s\n\nReply with {\"ok\":true}")
        #expect(!FileManager.default.fileExists(atPath: io.path))
        #expect(await runner.allWorkspacesWereEmpty)
    }

    @Test func codexWithoutImagesIsUnchanged() async throws {
        let catalog = try cliTestCatalog()
        let runner = CLIFakeRunner(id: .codex, catalog: catalog)
        _ = try await cliTestConnector(.codex, runner: runner, catalog: catalog).send(cliTestRequest(), model: "default")
        let generation = try #require(await runner.requests.last)
        #expect(!generation.arguments.contains("--image"))
        #expect(generation.stdin == Data("Reply with {\"ok\":true}".utf8))
    }
}

private let cliTestImages = [
    LLMImage(label: "Frame 1 at 3.20 s", mediaType: "image/jpeg", data: Data([0xFF, 0xD8, 0xFF, 0x01]), width: 320, height: 180),
    LLMImage(label: "Frame 2 at 7.45 s", mediaType: "image/jpeg", data: Data([0xFF, 0xD8, 0xFF, 0x02]), width: 320, height: 180),
]

private struct CLIErrorVector: Sendable {
    let id: ConnectorID
    let message: String
    let status: Int?
    let expected: LLMError
    static let values: [CLIErrorVector] = [
        .init(id: .claudeCode, message: "Not logged in · Please run /login", status: nil, expected: .cliSignedOut),
        .init(id: .claudeCode, message: "opaque", status: 403, expected: .cliSignedOut),
        .init(id: .claudeCode, message: "USAGE LIMIT reached", status: nil, expected: .planLimit(message: "USAGE LIMIT reached")),
        .init(id: .claudeCode, message: "opaque", status: 429, expected: .rateLimited(retryAfter: nil)),
        .init(id: .claudeCode, message: "Rate limit reached", status: nil, expected: .rateLimited(retryAfter: nil)),
        .init(id: .claudeCode, message: "Try again in 5 seconds", status: nil, expected: .rateLimited(retryAfter: nil)),
        .init(id: .claudeCode, message: "overloaded", status: nil, expected: .overloaded),
        .init(id: .claudeCode, message: "opaque", status: 529, expected: .overloaded),
        .init(id: .claudeCode, message: "Prompt is too long", status: nil, expected: .contextTooLong),
        .init(id: .claudeCode, message: "unknown failure", status: nil, expected: .cliFailed("unknown failure")),
        .init(id: .codex, message: "unexpected status 401 Unauthorized", status: nil, expected: .cliSignedOut),
        .init(id: .codex, message: "usage limit; 429", status: nil, expected: .planLimit(message: "usage limit; 429")),
        .init(id: .codex, message: "429 Too Many Requests", status: nil, expected: .rateLimited(retryAfter: nil)),
        .init(id: .codex, message: "Too many requests", status: nil, expected: .rateLimited(retryAfter: nil)),
        .init(id: .codex, message: "model_not_found", status: nil, expected: .modelNotFound("requested-model")),
        .init(id: .codex, message: "context window exceeded", status: nil, expected: .contextTooLong),
        .init(id: .codex, message: "unknown failure", status: nil, expected: .cliFailed("unknown failure")),
    ]
}

private actor CLIBlockedPreflightRunner: ProcessRunner {
    var started = false
    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        started = true
        do { try await Task.sleep(for: .seconds(30)) }
        catch { throw LLMError.cancelled }
        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
    }
}

private actor CLIFakeRunner: ProcessRunner {
    let id: ConnectorID
    let flags: [String]
    let generation: @Sendable (ProcessRequest) async throws -> ProcessResult
    var requests: [ProcessRequest] = []
    var allWorkspacesWereEmpty = true
    var allWorkspacesWerePrivate = true
    var schemasWereOutsideCWD = true
    var generationCount = 0
    var maximumActive = 0
    private var active = 0
    private var signedIn = true
    private var omittedFlags = Set<String>()
    private var serverFailure = false
    private var authenticationExitCode: Int32?
    private var authenticationFailure: LLMError?
    private var probeResults: [[String]: ProcessResult] = [:]
    private var probeFailures: [[String]: LLMError] = [:]
    var versionCount: Int { requests.filter { $0.arguments == ["--version"] }.count }

    init(id: ConnectorID, catalog: LLMCatalog, extraFlags: [String] = [],
         generation: (@Sendable (ProcessRequest) async throws -> ProcessResult)? = nil) {
        self.id = id
        let help = cliTestProvider(catalog, id)["cli"]?.testObject?["detect"]?.testObject?["help"]?.testObject ?? [:]
        self.flags = (help["requiredFlags"]?.testStrings ?? []) + (help["optionalFlags"]?.testStrings ?? []) + extraFlags
        self.generation = generation ?? { _ in cliTestResult(id == .claudeCode ? cliClaudeSuccess : cliCodexSuccess) }
    }
    func omit(_ flags: Set<String>) { omittedFlags = flags }
    func setSignedIn(_ value: Bool) { signedIn = value }
    func setServerFailure(_ value: Bool) { serverFailure = value }
    func setAuthenticationExitCode(_ value: Int32) { authenticationExitCode = value }
    func setAuthenticationFailure(_ value: LLMError) { authenticationFailure = value }
    func setProbeResult(_ arguments: [String], _ result: ProcessResult) { probeResults[arguments] = result }
    func setProbeFailure(_ arguments: [String], _ failure: LLMError) { probeFailures[arguments] = failure }
    func clearProbeOverrides() { probeResults = [:]; probeFailures = [:] }
    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        requests.append(request)
        active += 1
        maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        let contents = try FileManager.default.contentsOfDirectory(atPath: request.workingDirectory.path)
        allWorkspacesWereEmpty = allWorkspacesWereEmpty && contents.isEmpty
        let attributes = try FileManager.default.attributesOfItem(atPath: request.workingDirectory.path)
        allWorkspacesWerePrivate = allWorkspacesWerePrivate && (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700
        if let failure = probeFailures[request.arguments] { throw failure }
        if let result = probeResults[request.arguments] { return result }
        if request.arguments == ["-lc", "printf %s \"$PATH\""] { return cliTestResult("/simulated/login/path") }
        if request.arguments == ["-lc", "command -v claude"] { return cliTestResult("/bin/sh\nignored second line") }
        if request.arguments == ["--version"] { return cliTestResult(id == .claudeCode ? "2.1.309 (Claude Code)" : "codex-cli 0.163.0-alpha.10.2") }
        if request.arguments.contains("--help") { return cliTestResult(flags.filter { !omittedFlags.contains($0) }.joined(separator: "\n")) }
        if request.arguments == ["features", "list"] {
            return cliTestResult("shell_tool stable false\nplugins removed false\nbrowser_use in development true\nunknown_feature stable true\n")
        }
        if request.arguments == ["auth", "status", "--json"] {
            if let authenticationFailure { throw authenticationFailure }
            return cliTestResult(signedIn ? #"{"loggedIn":true,"authMethod":"api_key","account":"discarded"}"# : #"{"loggedIn":false,"authMethod":"none"}"#, exit: authenticationExitCode ?? (signedIn ? 0 : 1))
        }
        if request.arguments == ["login", "status"] {
            if let authenticationFailure { throw authenticationFailure }
            return cliTestResult(signedIn ? "Logged in using an API key" : "Not logged in", exit: authenticationExitCode ?? (signedIn ? 0 : 1))
        }
        if request.arguments.first == "app-server" {
            if serverFailure { throw LLMError.timeout }
            return cliTestResult(#"{"id":1,"result":{}}"# + "\n" + #"{"id":2,"result":{"data":[{"id":"listed","displayName":"Listed model","isDefault":true,"hidden":false,"supportedReasoningEfforts":[{"reasoningEffort":"low"}]},{"id":"hidden","hidden":true},{"id":"listed","displayName":"duplicate"}]}}"# + "\n")
        }
        generationCount += 1
        request.skillDraftDispatch?.markSent()
        if let schemaIndex = request.arguments.firstIndex(of: "--output-schema") {
            let schemaPath = request.arguments[schemaIndex + 1]
            schemasWereOutsideCWD = schemasWereOutsideCWD && !schemaPath.hasPrefix(request.workingDirectory.path + "/")
            #expect(FileManager.default.fileExists(atPath: schemaPath))
        }
        return try await generation(request)
    }
}

private actor CLITestLog: Redacting {
    private var redactor = Redactor(homeDirectory: "/test/home")
    private var cancelOnWarning = false
    var entries: [LogEntry] = []
    func cancelWhenWritingWarning() { cancelOnWarning = true }
    func register(secret: String) { redactor.register(secret: secret) }
    func redact(_ message: String) -> String { redactor.redact(message) }
    func write(_ entry: LogEntry) {
        entries.append(LogEntry(level: entry.level, category: entry.category, message: redactor.redact(entry.message)))
        if cancelOnWarning && entry.level == .warn { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

final class CLITestDirectory: Sendable {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("VoxClip-CLI-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

private func cliTestCatalog() throws -> LLMCatalog {
    LLMCatalog(document: try FixtureLoader.decode(JSONValue.self, at: "catalog/llm-providers.json"))
}

private func isolatedCodexCatalog() throws -> LLMCatalog {
    var document = try #require(cliTestCatalog().document.aiObject)
    document["connectors"] = .array(document["connectors"]!.aiArray.map { entry in
        guard entry[ai: "id"].aiString == "codex", var fields = entry.aiObject,
              var cli = fields["cli"]?.aiObject else { return entry }
        cli["searchPaths"] = .object(["macos": .array([])])
        fields["cli"] = .object(cli)
        return .object(fields)
    })
    return LLMCatalog(document: .object(document))
}

private func installCodexFixture(in directory: CLITestDirectory, path: String, version: String,
                                 compatible: Bool = true) throws -> URL {
    let executable = directory.url.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    let flags = "--json --output-schema --output-last-message --skip-git-repo-check --ephemeral --ignore-user-config --sandbox --cd --model"
    try """
    #!/bin/sh
    case "$*" in
        '--version') printf '%s\\n' 'codex-cli \(version)' ;;
        'exec --help') printf '%s\\n' '\(compatible ? flags : "--json")' ;;
        'features list') exit 0 ;;
        'login status') printf '%s\\n' 'Logged in using ChatGPT' ;;
        *) exit 88 ;;
    esac
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    return executable
}

private func cliTestAuthCatalog(_ id: ConnectorID, changes: [String: JSONValue]) throws -> LLMCatalog {
    var document = try #require(cliTestCatalog().document.aiObject)
    document["connectors"] = .array(document["connectors"]!.aiArray.map { entry in
        guard entry[ai: "id"].aiString == id.rawValue, var fields = entry.aiObject,
              var cli = fields["cli"]?.aiObject, var detect = cli["detect"]?.aiObject,
              var auth = detect["auth"]?.aiObject else { return entry }
        auth.merge(changes) { _, replacement in replacement }
        detect["auth"] = .object(auth)
        cli["detect"] = .object(detect)
        fields["cli"] = .object(cli)
        return .object(fields)
    })
    return LLMCatalog(document: .object(document))
}

private func cliTestProvider(_ catalog: LLMCatalog, _ id: ConnectorID) -> [String: JSONValue] {
    catalog.document.testObject?["connectors"]?.testArray?.compactMap(\.testObject).first {
        $0["id"]?.testString == id.rawValue
    } ?? [:]
}

private func cliTestConnector(_ id: ConnectorID, runner: any ProcessRunner, catalog: LLMCatalog,
                              directory: URL = FileManager.default.temporaryDirectory,
                              executable: URL = URL(fileURLWithPath: "/bin/sh")) -> CLIConnector {
    CLIConnector(id: id, runner: runner, catalog: catalog, log: CLITestLog(), executable: executable,
                 environment: ["PATH": "/test/minimal/path", "VOXCLIP_TEST_SENTINEL": "inherited"],
                 temporaryDirectory: directory, loginShellPATH: "/test/login/path")
}

private func cliTestRequest() -> LLMRequest {
    LLMRequest(feature: .test, system: "You are a JSON API.", instruction: "Reply with {\"ok\":true}",
        schemaName: "test", schema: .object(["type": .string("object"), "required": .array([.string("ok")]),
            "properties": .object(["ok": .object(["type": .string("boolean")])])]),
        maxOutputTokens: 100, effort: .low, timeout: .seconds(120), tag: "test")
}

private func cliTestResult(_ text: String, exit: Int32 = 0) -> ProcessResult {
    ProcessResult(exitCode: exit, stdout: Data(text.utf8), stderr: Data())
}

private struct CLIReviewKeys: KeyProvider {
    func key(for account: String) async throws -> String? {
        Issue.record("CLI execution must not request VoxClip API credentials")
        return nil
    }
}

private func cliTestTextResult(_ id: ConnectorID, text: String, stop: String? = nil) throws -> ProcessResult {
    let value: JSONValue
    if id == .claudeCode {
        value = .object(["type": .string("result"), "is_error": .bool(false), "result": .string(text),
                         "stop_reason": stop.map(JSONValue.string) ?? .string("end_turn")])
    } else {
        value = .object(["type": .string("item.completed"), "item": .object([
            "type": .string("agent_message"), "text": .string(text)])])
    }
    var output = try JSONEncoder().encode(value)
    if id == .codex { output.append(Data("\n{\"type\":\"turn.completed\"}\n".utf8)) }
    return ProcessResult(exitCode: 0, stdout: output, stderr: Data())
}

private let cliClaudeSuccess = #"{"type":"result","is_error":false,"structured_output":{"ok":true},"modelUsage":{"claude-haiku-5-5":{"outputTokens":68}},"usage":{"input_tokens":2,"output_tokens":68,"cache_read_input_tokens":0,"cache_creation_input_tokens":1048}}"#
private let cliCodexSuccess = #"{"type":"thread.started","thread_id":"synthetic-thread"}"# + "\n" +
    #"{"type":"turn.started"}"# + "\n" +
    #"{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"{\"ok\":true}"}}"# + "\n" +
    #"{"type":"turn.completed","usage":{"input_tokens":12240,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":15,"reasoning_output_tokens":0}}"# + "\n"

private extension JSONValue {
    var testObject: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
    var testArray: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    var testString: String? { if case .string(let value) = self { value } else { nil } }
    var testStrings: [String] { testArray?.compactMap(\.testString) ?? [] }
}
