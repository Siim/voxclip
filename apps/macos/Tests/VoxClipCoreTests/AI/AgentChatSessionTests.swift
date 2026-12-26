import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct AgentChatSessionTests {
    @Test func sharedMarkMapping() throws {
        struct Vector: Decodable {
            let rotation: Int
            let flipped: Bool
            let crop: ClipEffect.Rect
            let marks: [FrameMark]
        }
        let vectors = try JSONDecoder().decode([Vector].self, from: FixtureLoader.data("fixtures/agent-chat/mark-mapping.json"))
        for vector in vectors {
            let controls = ProjectClipControls(clipId: "c1", flipHorizontal: vector.flipped, rotationDegrees: vector.rotation)
            for mark in vector.marks {
                let source = mark.unmapped(controls: controls, crop: vector.crop)
                #expect(source.region != nil)
                let shown = source.mapped(controls: controls, crop: vector.crop)
                #expect(shown.vertices.count == mark.vertices.count)
                for (actual, expected) in zip(shown.vertices, mark.vertices) {
                    #expect(abs(actual.x - expected.x) < 1e-9)
                    #expect(abs(actual.y - expected.y) < 1e-9)
                }
            }
        }
        let mark = vectors[7].marks[1]
        let controls = ProjectClipControls(clipId: "c1", rotationDegrees: 90)
        let source = mark.unmapped(controls: controls, crop: .init(x: 0.2, y: 0, width: 0.5, height: 1))
        #expect(abs(source.vertices[0].x - 0.26) < 1e-9)
        #expect(abs(source.vertices[0].y - 0.675) < 1e-9)
    }

    @Test func preparesAnUnsavedSkillFromAFinishedTurn() async throws {
        struct Replay: Decodable {
            let message: String; let reply: String; let recipe: String; let invalid: String
            let paidConnectors: [ConnectorID]
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/save-as-skill.json")
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: .object(["say": .string(replay.reply), "calls": .array([]), "done": .bool(true)]), model: model, stop: .complete) },
            { request, model in
                #expect(request.instruction.contains(replay.message))
                #expect(!request.system.contains(replay.message))
                return RawCompletion(object: .object(["markdown": .string(replay.recipe)]), model: model, stop: .complete)
            },
            { _, model in RawCompletion(object: .object(["markdown": .string(replay.invalid)]), model: model, stop: .complete) }
        ])
        let session = try syntheticSession(connector)
        await session.send(.init(text: replay.message))
        let turn = try #require(session.project.agentThread?.turns.last)
        let shared = try SharedResources.locate()
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = SkillEditorStore(shared: shared.root, data: data)
        let prepared = try await AgentSkillDraft.prepare(turn, shared: shared, connector: connector)
        #expect(prepared.maximumUSD == nil)
        #expect(try await prepared.send(approved: false) == replay.recipe)
        #expect(!FileManager.default.fileExists(atPath: data.path))
        #expect(try store.validate(replay.recipe, creating: true) == "trim-quiet-tail")
        await #expect(throws: SkillEditorStore.EditError.self) { _ = try await prepared.send(approved: false) }
        #expect(session.project.agentThread?.turns.last == turn)

        let billed = ScriptedConnector(authMethod: "api_key", script: [{ request, model in
            #expect(request.agentChatKeyApproved && request.exactSingleSend && (request.claudeBudgetUSD ?? 0) > 0)
            return RawCompletion(object: .object(["markdown": .string(replay.recipe)]), model: model, stop: .complete)
        }])
        let quote = try await AgentSkillDraft.prepare(turn, shared: shared, connector: billed)
        #expect((quote.maximumUSD ?? 0) > 0)
        await #expect(throws: SkillEditorStore.EditError.self) { _ = try await quote.send(approved: false) }
        #expect(await billed.requests.isEmpty)
        await #expect(throws: SkillEditorStore.EditError.self) { _ = try await quote.send(approved: true) }
        #expect(try await quote.send(approved: true, keyApproved: true) == replay.recipe)

        var codexTurn = turn
        codexTurn.connector = ConnectorID.codex.rawValue
        let codex = ScriptedConnector(id: .codex, authMethod: "api_key", script: [])
        let uncapped = await #expect(throws: SkillEditorStore.EditError.self) {
            _ = try await AgentSkillDraft.prepare(codexTurn, shared: shared, connector: codex)
        }
        #expect(uncapped?.message == "VoxClip can’t cap this request with a Codex API key.")
        #expect(await codex.requests.isEmpty)

        for id in replay.paidConnectors {
            let charges = Mutex(0)
            let refused = AgentSkillDraft.Dispatch { charges.withLock { $0 += 1 } }
            let started = AgentSkillDraft.Dispatch { charges.withLock { $0 += 1 } }
            let paid = ScriptedConnector(id: id, authMethod: "api_key", script: [{ _, _ in
                #expect(!refused.wasSent)
                throw LLMError.cancelled
            }, { request, model in
                #expect(!started.wasSent)
                #expect(request.skillDraftDispatch === started)
                request.skillDraftDispatch?.markSent()
                request.skillDraftDispatch?.markSent()
                #expect(started.wasSent)
                #expect(charges.withLock { $0 } == 1)
                return RawCompletion(object: .object(["markdown": .string(replay.recipe)]), model: model, stop: .complete)
            }])
            var paidTurn = turn
            paidTurn.connector = id.rawValue
            let prepared = try await AgentSkillDraft.prepare(paidTurn, shared: shared, connector: paid)
            await #expect(throws: LLMError.self) { _ = try await prepared.send(approved: true, keyApproved: true, dispatch: refused) }
            #expect(!refused.wasSent)
            #expect(charges.withLock { $0 } == 0)
            #expect(try await prepared.send(approved: true, keyApproved: true, dispatch: started) == replay.recipe)
        }
    }

    @Test func noteRequestStartsANewTurnWhileWaiting() async throws {
        struct Replay: Decodable {
            let firstMessage: String
            let waitingReply: JSONValue
            let skillReply: String
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/skill-while-waiting.json")
        let connector = ScriptedConnector(replies: [replay.waitingReply, reply(replay.skillReply)])
        let session = try syntheticSession(connector)
        let note = "At 0:00 in DJI_0010.MOV: Use the lantern payoff."
        await session.send(.init(text: replay.firstMessage))
        guard case .question = session.status else { Issue.record("Expected a question"); return }
        await session.send(.init(text: note), startsNewTurn: true)
        #expect(session.project.agentThread?.turns.map(\.request.text) == [replay.firstMessage, note])
    }

    @Test func sharedAimValidationAndLabels() throws {
        struct Vector: Decodable {
            let aim: AgentAim
            let duration: Double
            let valid: Bool
            let label: String?
            let clip: String?
            let words: String?
            let change: String?
            let region: ClipEffect.Rect?
        }
        let vectors = try ["aim-cases", "mark-cases"].flatMap { fixture in
            try JSONDecoder().decode([Vector].self, from: FixtureLoader.data("fixtures/agent-chat/\(fixture).json"))
        }
        for vector in vectors {
            let aim = vector.aim.normalized(duration: vector.duration, frameRate: 30)
            #expect((aim != nil) == vector.valid)
            #expect(aim?.label(clip: vector.clip, words: vector.words ?? "", change: vector.change) == vector.label)
            if let region = vector.region { #expect(aim?.shape?.region == region) }
        }
    }

    @Test func aimedRequestsReachPromptAndSavedTurns() async throws {
        let data = try FixtureLoader.data("fixtures/agent-chat/replays/aim.json")
        let requests = try JSONDecoder().decode([AgentTurn.Request].self, from: data)
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-proposals.json"))
        let connector = ScriptedConnector(replies: [reply("Corrected.", calls: [fixture[ai: "inside"]])] + requests.dropFirst().map { _ in reply("Checked.") })
        let session = try syntheticSession(connector)
        for request in requests { await session.send(request) }
        let prompts = await connector.requests
        let turns = try #require(session.project.agentThread?.turns)
        #expect(prompts.count == requests.count)
        #expect(turns.count == requests.count)
        for (index, kind) in ["clip", "moment", "range", "words", "change"].enumerated() {
            let block = prompts[index].instruction.components(separatedBy: "The creator is pointing at:\n").last ?? ""
            #expect(prompts[index].instruction.contains("The creator is pointing at:\n"))
            #expect(block.components(separatedBy: "\n\n")[0].contains("\"kind\":\"\(kind)\""))
            let encoded = try HarnessTools.json(turns[index].request)
            #expect(encoded[ai: "aim"][ai: "kind"].aiString == kind)
        }
        #expect(prompts[2].instruction.components(separatedBy: "The creator is pointing at:\n").last?.contains("\"id\":\"w11\"") == true)
        let wordBlock = prompts[3].instruction.components(separatedBy: "The creator is pointing at:\n").last?.components(separatedBy: "\n\n")[0]
        #expect(wordBlock?.contains("\"id\":\"w11\"") == true)
        #expect(wordBlock?.contains("\"id\":\"w12\"") == false)
        let changeBlock = prompts[4].instruction.components(separatedBy: "The creator is pointing at:\n").last?.components(separatedBy: "\n\n")[0]
        #expect(changeBlock?.contains("\"before\":") == true && changeBlock?.contains("\"after\":\"orbit\"") == true)
    }

    /// r23 C4: a run stopped while its marked picture is taken builds nothing once the picture comes back. It reads no live
    /// context or review level after the Stop, since the chat that supplies them may be gone, and sends nothing.
    @Test(.timeLimit(.minutes(5))) func aRunStoppedWhileItsMarkIsCapturedReadsNothingLiveAndSendsNothing() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request; let region: ClipEffect.Rect; let call: JSONValue }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let connector = ScriptedConnector(replies: [reply("Done.")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        // A capture still decoding its frame finishes when it finishes: the hold ignores the run's cancellation.
        let held = Mutex<CheckedContinuation<Void, Never>?>(nil)
        session.markedFrame = { _ in
            await withCheckedContinuation { continuation in held.withLock { $0 = continuation } }
            return image
        }
        let stopped = Mutex(false)
        let reads = Mutex<[String]>([])
        session.readContext = {
            if stopped.withLock({ $0 }) { reads.withLock { $0.append("context") } }
            return .init()
        }
        session.readReviewLevel = {
            if stopped.withLock({ $0 }) { reads.withLock { $0.append("review level") } }
            return .balanced
        }
        let sending = Task { await session.send(.init(text: "Blur this.", aim: replay.request.aim)) }
        try #require(await TestDeadline.until { held.withLock { $0 != nil } })
        session.stop()
        stopped.withLock { $0 = true }
        held.withLock { $0 }?.resume()
        _ = await sending.value
        await session.waitUntilIdle()
        #expect(reads.withLock { $0 }.isEmpty)
        #expect(await connector.requests.isEmpty)
    }

    /// Rewritten in r16 (#114 reconcile): an answer is an ordinary request, so one Stop catches after admission comes back
    /// once in the quote like any request, with no answer identity.
    @Test(.timeLimit(.minutes(5))) func anAnswerStoppedWhileItsMarkIsCapturedComesBackOnceLikeAnyRequest() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request; let region: ClipEffect.Rect; let call: JSONValue }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let connector = ScriptedConnector(replies: [asking, reply("Done.")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        let (released, release) = AsyncStream<Void>.makeStream()
        let capturing = Mutex(false)
        session.markedFrame = { _ in
            capturing.withLock { $0 = true }
            for await _ in released { break }
            return image
        }
        await session.send(.init(text: "Tighten the open clip"))
        let question = try #require(session.openQuestions.first, "status \(session.status)")

        // Stop lands after the answer was admitted, while its restored mark is captured, before anything went out (#112): it
        // comes back once, as the request it is, never as a steer.
        let answering = Task { await session.send(.init(text: "Crisp", aim: replay.request.aim), answering: question.turn) }
        try #require(await TestDeadline.until { capturing.withLock { $0 } })
        session.stop()
        release.yield()
        release.finish()
        _ = await answering.value
        await session.waitUntilIdle()
        let refused = session.takeRefusedRequests()
        #expect(refused.count == 1)
        let entry = try #require(refused.first)
        #expect(entry.reason == AgentChatSession.stoppedBeforeSentReason)
        // r16: an answer is an ordinary request, so it keeps its own aim, not the asking turn's.
        #expect(entry.request.text == "Crisp" && entry.request.aim == replay.request.aim)
        #expect(await connector.requests.count == 1)
    }

    /// N2 (#112): a saved queued row run on, then stopped after admission while its mark is recaptured, before anything
    /// went out. Its refusal names the saved row, so a revert to the version with that row holds it once and nothing else.
    @Test(.timeLimit(.minutes(5))) func aSavedRowStoppedWhileItsMarkIsCapturedNamesItsRowForARevert() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request; let region: ClipEffect.Rect; let call: JSONValue }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let connector = ScriptedConnector(replies: [reply("Done.")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        var project = session.project
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: replay.request,
                      connector: "claude-code", model: "fixture", state: .queued),
        ])
        session.reloadProject(project)
        let saved = session.project
        try #require(session.queuedRequests.map(\.request.text) == [replay.request.text])
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        let (released, release) = AsyncStream<Void>.makeStream()
        let capturing = Mutex(false)
        session.markedFrame = { _ in
            capturing.withLock { $0 = true }
            for await _ in released { break }
            return image
        }

        #expect(session.resumeQueued() == nil)
        try #require(await TestDeadline.until { capturing.withLock { $0 } })
        session.stop()
        release.yield()
        release.finish()
        await session.waitUntilIdle()
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.sourceTurnID) == ["t1"])
        session.reloadProject(saved)
        #expect(session.queuedRequests.map(\.request.text) == [replay.request.text])
        #expect(await connector.requests.isEmpty)
    }

    @Test func markedFrameReachesOnlyImageCapableSelectedConnector() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request; let region: ClipEffect.Rect; let call: JSONValue }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let selected = ScriptedConnector(replies: [reply("Blurred. The blur holds still.", calls: [replay.call])])
        await selected.setImageSupport(true)
        let session = try syntheticSession(selected)
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { aim in aim.isSameMark(replay.request.aim) ? image : nil }
        let placed = try #require(replay.request.aim?.resolvingMark(in: session.project)?.seconds)
        #expect(placed != replay.request.aim?.seconds)
        await session.send(replay.request)
        let prompt = try #require(await selected.requests.first, "Chat stopped at \(session.status)")
        #expect(prompt.instruction.contains("\"kind\":\"mark\""))
        #expect(!prompt.instruction.contains("\"seconds\":9.9"))
        #expect(session.project.agentThread?.turns.last?.request.aim?.seconds == placed)
        #expect(prompt.instruction.contains("\"shape\":{\"h\":0.25"))
        #expect(prompt.images == [image])
        #expect(session.project.clipEffects.first(where: { $0.kind == .blur })?.rect == replay.region)
        let persisted = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(persisted.agentThread?.turns.last?.request.aim?.isSameMark(replay.request.aim) == true)

        let fallback = ScriptedConnector(id: .ollama, replies: [reply("I see the coordinates.")])
        let textSession = try syntheticSession(fallback)
        textSession.markedFrame = { _ in Issue.record("Text-only connector should not read a marked frame"); return image }
        await textSession.send(replay.request)
        let text = try #require(await fallback.requests.first)
        #expect(text.images.isEmpty)
        #expect(text.instruction.contains("\"region\":"))
    }

    @Test func steeredMarkSendsItsPictureWithTheSteer() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked screen.")
        let connector = ScriptedConnector(script: [
            { _, model in .init(object: readStep, model: model, stop: .complete) },
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { aim in aim.isSameMark(replay.request.aim) ? image : nil }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.request.aim?.clipId))) }
        for await _ in entered { break }
        await session.steer(replay.request)
        release.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 3, "Chat stopped at \(session.status)")
        let images = requests.map(\.images)
        #expect(images == [[], [], [image]])
        let steered = requests.last?.instruction ?? ""
        #expect(steered.contains("\"kind\":\"mark\""))
    }

    /// #114 Y5: a marked steer counts as sent only when its request goes out. Stopped while its picture is being prepared, it
    /// is dropped and quoted once, and no request carries it.
    @Test func aMarkedSteerStoppedWhileItsPictureIsPreparedIsQuoted() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked screen.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return image
        }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.request.aim?.clipId))) }
        for await _ in entered { break }
        await session.steer(replay.request)
        release.yield(())
        for await _ in framing { break }
        session.stop()
        finishFrame.yield(())
        await sending.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        let notices = quoted(session)
        #expect(notices == [AgentChatSession.notSentNotice([replay.request.text])])
    }

    /// #114 Z7: a marked steer that arrived during the last step becomes its own follow-up turn. It counts as sent only when
    /// that turn's request goes out: stopped while its picture is prepared, it is quoted once and never reaches a later
    /// request as the creator's message. r16 (#112 R4): it was admitted, so its row stays, stopped.
    @Test func aPromotedMarkedSteerStoppedWhileItsPictureIsPreparedIsQuotedAndNeverSent() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let doneStep = reply("Tidied the clip.")
        let laterStep = reply("The ending is already tight.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: doneStep, model: model, stop: .complete)
            },
            { _, model in .init(object: laterStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector, budget: 1)
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return image
        }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.request.aim?.clipId))) }
        for await _ in entered { break }
        await session.steer(replay.request)
        release.yield(())
        for await _ in framing { break }
        session.stop()
        finishFrame.yield(())
        await sending.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        let notices = quoted(session)
        #expect(notices == [AgentChatSession.notSentNotice([replay.request.text])])
        #expect(session.project.agentThread?.turns.first { $0.request.text == replay.request.text }?.state == .stopped)

        await session.send(.init(text: "Tighten the ending."))
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(try messageData(try #require(requests.last?.instruction))["text"] as? String == "Tighten the ending.")
        // r17 (R1): the stopped row stays local; its text never went out, so it is absent from the whole next instruction.
        #expect(requests.last?.instruction.contains(replay.request.text) == false)
        #expect(notices.count == 1)

        // Reopened, the stopped row with no reply, steps or changes still counts as never sent.
        let reopenedConnector = ScriptedConnector(replies: [reply("Opened.")])
        let reopened = try AgentChatSession(project: session.project, shared: SharedResources.locate(), connector: reopenedConnector, model: "fixture")
        await reopened.send(.init(text: "Open on the result."))
        let reopenedRequests = await reopenedConnector.requests
        #expect(reopenedRequests.count == 1)
        #expect(reopenedRequests.first?.instruction.contains(replay.request.text) == false)
        #expect(reopenedRequests.first?.instruction.contains("Tighten the ending.") == true)
    }

    /// The thread history line of an instruction: the one place both prompt builders put earlier turns (r18 V1).
    private static func threadHistory(_ instruction: String) -> String {
        guard let header = instruction.range(of: "THREAD HISTORY (data)\n") else { return "" }
        let rest = instruction[header.upperBound...]
        return String(rest[..<(rest.firstIndex(of: "\n") ?? rest.endIndex)])
    }

    /// The message a request carries, read from its instruction.
    private static func currentMessage(_ instruction: String) -> String {
        let marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n"
        guard let range = instruction.range(of: marker) else { return instruction }
        return String(instruction[range.upperBound...].prefix { $0 != "\n" })
    }

    /// The steering block of an instruction. Empty when this request carried no steer.
    private static func steeringBlock(_ instruction: String) -> String {
        let marker = "The user added while you worked:\n"
        guard let range = instruction.range(of: marker) else { return "" }
        let rest = instruction[range.upperBound...]
        if let end = rest.range(of: "\n\n") { return String(rest[..<end.lowerBound]) }
        return String(rest)
    }

    /// r18 (V1, T1/S1): a request admitted and running but not past its connector gate never goes out in another clip's
    /// history. A's picture capture is held while B, on the other clip, builds and sends its step, with A alone stopped
    /// before or after that: B's whole instruction lacks A's text, and A comes back in the quote.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func aRequestBeforeItsGateNeverGoesOutInAnotherClipsHistory(stopsFirst: Bool) async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let connector = ScriptedConnector(replies: [reply("Polished clip two.")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector, budget: 1)
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return image
        }
        let first = Task { await session.send(replay.request) }
        for await _ in framing { break }
        let held = try #require(session.project.agentThread?.turns.last { $0.request.text == replay.request.text })
        if stopsFirst { session.stop(turnID: held.id) }
        await session.send(.init(text: "Polish this clip.", aim: .clip("clip-9a0b")))
        try #require(await TestDeadline.until { await connector.requests.count == 1 })
        let sent = try #require(await connector.requests.first?.instruction)
        #expect(sent.contains("Polish this clip."))
        #expect(!sent.contains(replay.request.text))
        if !stopsFirst { session.stop(turnID: held.id) }
        finishFrame.yield(())
        await first.value
        await session.waitUntilIdle()
        #expect(quoted(session) == [AgentChatSession.notSentNotice([replay.request.text])])
        #expect(await connector.requests.count == 1)
    }

    /// r18 (V1, S1 control): a request that crossed its connector gate and still runs is in another clip's history.
    @Test(.timeLimit(.minutes(5))) func aSentRequestStillRunningStaysInAnotherClipsHistory() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let tidied = reply("Tidied clip one."), polished = reply("Polished clip two.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: tidied, model: model, stop: .complete)
            },
            { _, model in .init(object: polished, model: model, stop: .complete) }
        ])
        let session = try syntheticSession(connector, budget: 1)
        let first = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip("clip-2f1c"))) }
        for await _ in entered { break }
        await session.send(.init(text: "Polish this clip.", aim: .clip("clip-9a0b")))
        try #require(await TestDeadline.until { await connector.requests.count == 2 })
        #expect(Self.threadHistory(try #require(await connector.requests.last?.instruction)).contains("Tidy this clip."))
        release.yield(())
        await first.value
        await session.waitUntilIdle()
    }

    /// r18 (V1, MACFIXES1, REGRESSIONS1): a turn whose request never went out keeps its hand edits in history, without its
    /// text. Stopped before its send, it takes the hand edit logged as the newest row; the next request's thread names that
    /// edit and never the stopped text, in this session and after a reopen.
    @Test(.timeLimit(.minutes(5))) func aNeverSentTurnKeepsItsHandEditsInHistoryWithoutItsText() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let connector = ScriptedConnector(replies: [reply("Tightened the ending.")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector, budget: 1)
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return nil
        }
        let first = Task { await session.send(replay.request) }
        for await _ in framing { break }
        session.stop()
        finishFrame.yield(())
        await first.value
        #expect(quoted(session) == [AgentChatSession.notSentNotice([replay.request.text])])
        // The hand edit lands on the newest row that isn't queued: the stopped one.
        var edited = session.project
        let index = try #require(edited.agentThread?.turns.lastIndex { $0.state != .queued })
        #expect(edited.agentThread?.turns[index].request.text == replay.request.text)
        edited.agentThread?.turns[index].events.append(.init(kind: .hand, undoName: "Change the music", target: "Clip 1", at: Date()))
        session.updateProject(edited)
        // Both prompt builders read this history; the harness request (Claude Code, Codex) gets it whole.
        let history = AgentChatPrompt.text(.array(session.history(excluding: "next")))
        #expect(history.contains("Change the music") && !history.contains(replay.request.text))
        let next = AgentTurn(id: "next", createdAt: Date(), request: .init(text: "Now tighten the ending."), connector: "claudeCode", model: "fixture")
        let harness = try AgentChatPrompt(shared: SharedResources.locate()).harnessInstruction(
            turn: next, thread: session.history(excluding: "next"), aim: .object(["kind": .string("clip")]), steering: [],
            reviewLevel: .balanced, claude: false)
        #expect(harness.contains("Change the music"))
        #expect(!harness.contains(replay.request.text))

        await session.send(.init(text: "Now tighten the ending."))
        #expect(await connector.requests.count == 1)
        let thread = Self.threadHistory(try #require(await connector.requests.last?.instruction))
        #expect(thread.contains("Change the music"))
        #expect(!(await connector.requests.last?.instruction.contains(replay.request.text) ?? true))

        let reopenedConnector = ScriptedConnector(replies: [reply("Opened.")])
        let reopened = try AgentChatSession(project: session.project, shared: SharedResources.locate(), connector: reopenedConnector, model: "fixture")
        await reopened.send(.init(text: "Open on the result."))
        let afterReopen = try #require(await reopenedConnector.requests.first?.instruction)
        #expect(Self.threadHistory(afterReopen).contains("Change the music"))
        #expect(!afterReopen.contains(replay.request.text))
        #expect(afterReopen.contains("Now tighten the ending."))
    }

    #if DEBUG
    /// r18 (V1, S5): a request that fails before it reaches its connector, as when the tool host can't start, stays never
    /// sent: its failed row stays, and its text never reaches a later request.
    @Test(.timeLimit(.minutes(5))) func aRequestThatFailsBeforeItsConnectorNeverGoesOutLater() async throws {
        struct HostDidNotStart: Error {}
        let connector = ScriptedConnector(replies: [reply("Tightened.")])
        let session = try syntheticSession(connector, budget: 1)
        session.preparingRequest = { throw HostDidNotStart() }
        await session.send(.init(text: "Blur the logo."))
        session.preparingRequest = nil
        #expect(await connector.requests.isEmpty)
        #expect(session.project.agentThread?.turns.last?.state == .failed)
        await session.send(.init(text: "Tighten the ending."))
        let sent = try #require(await connector.requests.first?.instruction)
        #expect(sent.contains("Tighten the ending."))
        #expect(!sent.contains("Blur the logo."))
    }

    /// r19 (W2): an answer that fails before its connector isn't kept for Continue. Its card answers again (r18 V4), and
    /// Continue sends nothing, so the question is never answered twice.
    @Test(.timeLimit(.minutes(5))) func anAnswerThatFailsBeforeItsConnectorIsNeverContinued() async throws {
        struct HostDidNotStart: Error {}
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let connector = ScriptedConnector(replies: [asking, reply("Made it crisp."), reply("Made it warm.")])
        let session = try syntheticSession(connector, budget: 1)
        await session.send(.init(text: "Tighten the opening.", aim: .clip("clip-2f1c")))
        let card = try #require(session.openQuestions.first)
        session.preparingRequest = { throw HostDidNotStart() }
        await session.send(.init(text: "Make it gentle.", aim: .clip("clip-2f1c")), answering: card.turn)
        session.preparingRequest = nil
        #expect(await connector.requests.count == 1)
        #expect(session.project.agentThread?.turns.last?.state == .failed)
        #expect(session.liveTurnIDs(in: .resumable).isEmpty)
        #expect(session.openQuestions.map(\.turn) == [card.turn])
        await session.resume()
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 1)
        await session.send(.init(text: "Crisp", aim: .clip("clip-2f1c")), answering: card.turn)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked: “Pick a tone” My answer: Crisp") == true)
        #expect(!(requests.last?.instruction.contains("Make it gentle.") ?? true))
        #expect(session.openQuestions.isEmpty)
    }

    /// r19 (W3): after a reopen, a failed turn with no reply, no steps and no changes counts as never sent, as a stopped one
    /// does: its text never reaches the agent, while a hand edit logged on it still does.
    @Test(.timeLimit(.minutes(5))) func aReopenedFailedTurnThatNeverRepliedNeverGoesOut() async throws {
        struct HostDidNotStart: Error {}
        let connector = ScriptedConnector(replies: [reply("Tightened.")])
        let session = try syntheticSession(connector, budget: 1)
        session.preparingRequest = { throw HostDidNotStart() }
        await session.send(.init(text: "Blur the logo."))
        session.preparingRequest = nil
        var edited = session.project
        let index = try #require(edited.agentThread?.turns.lastIndex { $0.state == .failed })
        #expect(edited.agentThread?.turns[index].summary.isEmpty == true)
        edited.agentThread?.turns[index].events.append(.init(kind: .hand, undoName: "Change the music", target: "Clip 1", at: Date()))
        session.updateProject(edited)
        let reopenedConnector = ScriptedConnector(replies: [reply("Opened.")])
        let reopened = try AgentChatSession(project: session.project, shared: SharedResources.locate(), connector: reopenedConnector, model: "fixture")
        await reopened.send(.init(text: "Open on the result."))
        let sent = try #require(await reopenedConnector.requests.first?.instruction)
        #expect(Self.threadHistory(sent).contains("Change the music"))
        #expect(!sent.contains("Blur the logo."))
        #expect(sent.contains("Open on the result."))
    }

    /// A steer taken for a step that fails before the connector is quoted or converted, and a later Continue does not
    /// send it again inside that turn (#145).
    @Test(.timeLimit(.minutes(5))) func aSteerThatNeverReachedTheConnectorIsLeftOutOfTheResume() async throws {
        struct HostDidNotStart: Error {}
        let reading = reply("Reading the clip.", done: false)
        let done = reply("Done.")
        let started = Gate()
        let release = Gate()
        let connector = ScriptedConnector(script: [
            { _, model in
                await started.open()
                await release.wait()
                return RawCompletion(object: reading, model: model, stop: .complete)
            },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let session = try syntheticSession(connector, budget: 2)
        defer { session.close(); Task { await release.open() } }
        var builds = 0
        session.preparingRequest = {
            builds += 1
            if builds >= 2 { throw HostDidNotStart() }
        }
        let running = Task { await session.send(.init(text: "Tighten the opening.", aim: .clip("clip-2f1c"))) }
        await started.wait()
        #expect(await session.steer(.init(text: "Add a lower third.", aim: .clip("clip-2f1c"))) == nil)
        await release.open()
        await running.value
        await session.waitUntilIdle()
        session.preparingRequest = nil
        await session.resume()
        await session.waitUntilIdle()
        let requests = await connector.requests
        let resumed = requests.last { Self.currentMessage($0.instruction).contains("Tighten the opening.") }
        let sent = try #require(resumed?.instruction)
        #expect(!Self.steeringBlock(sent).contains("Add a lower third."))
    }
    #endif

    /// r18 (V4, RULEHOLES3): an answer Stop catches after it was admitted but before it reached its connector never went out,
    /// so its stopped row doesn't close its own question: the answer is quoted, the card can answer again, and that answer
    /// carries the question.
    @Test(.timeLimit(.minutes(5))) func anAnswerStoppedBeforeItsConnectorLeavesItsQuestionOpen() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let connector = ScriptedConnector(replies: [asking, reply("Made it crisp.")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector, budget: 1)
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return nil
        }
        await session.send(.init(text: "Tighten the opening.", aim: .clip("clip-2f1c")))
        let card = try #require(session.openQuestions.first)
        let answering = Task { await session.send(replay.request, answering: card.turn) }
        for await _ in framing { break }
        session.stop()
        finishFrame.yield(())
        await answering.value
        await session.waitUntilIdle()
        #expect(session.takeRefusedRequests().map(\.request.text) == [replay.request.text])
        #expect(session.openQuestions.map(\.turn) == [card.turn])
        #expect(!session.hasRunningRequests(in: card.scope) && !session.hasWaitingRequests(in: card.scope))
        session.markedFrame = nil
        await session.send(.init(text: "Crisp", aim: .clip("clip-2f1c")), answering: card.turn)
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked: “Pick a tone” My answer: Crisp") == true)
        #expect(!(requests.last?.instruction.contains(replay.request.text) ?? true))
        #expect(session.openQuestions.isEmpty)
    }

    /// #114 J1, OM2, OW3, r16 (map): leftover steers become saved queued rows (#112). When that save is refused (here the
    /// steer is too large for the thread), nothing went: one connector call, no line saying its cut mark went with its clip,
    /// and the steer is quoted once with the full-chat reason. Nothing waits and the session is free.
    @Test(.timeLimit(.minutes(5))) func aSteerWhoseRowCannotBeSavedIsQuotedAndNeverSaidToGo() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let doneStep = reply("Tidied the clip.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: doneStep, model: model, stop: .complete)
            }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector, budget: 1)
        session.markedFrame = { _ in Issue.record("A cut mark should not read a frame"); return nil }
        var cuts: [AgentAim] = []
        session.onMarkCut = { cuts.append($0) }
        var steer = replay.request
        steer.text += String(repeating: "a", count: 2 * 1024 * 1024)
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.cut.clipId))) }
        for await _ in entered { break }
        await session.steer(steer)
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        release.yield(())
        await sending.value
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 1)
        #expect(cuts.isEmpty)
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [steer.text])
        #expect(refused.map(\.reason) == [AgentChatSession.chatFullReason])
        #expect(session.queuedRequests.isEmpty && !session.isBusy)
        #expect(session.project.agentThread?.turns.contains { $0.request.text == steer.text } == false)
    }


    @Test func markOnASpedUpClipNamesOneFrameAndItsEditedTime() throws {
        struct Vector: Decodable {
            let project: String, clipId: String, speed: Double, seconds: Double, shape: FrameMark
            let edited: Double, rendered: Double, clip: String, label: String
        }
        let vector = try JSONDecoder().decode(Vector.self, from: FixtureLoader.data("fixtures/agent-chat/mark-speed.json"))
        var project = try ContextDemoProject.upgradeToV4(ProjectJSON.decode(FixtureLoader.data("fixtures/\(vector.project)")))
        project.clipControls = [ProjectClipControls(clipId: vector.clipId, speed: vector.speed)]
        let mark = try #require(AgentAim.mark(vector.clipId, seconds: vector.seconds, shape: vector.shape, project: project))
        let time = try #require(mark.markFrameTime(in: project))
        #expect(abs(time.edited - vector.edited) < 1e-6)
        #expect(abs(time.rendered - vector.rendered) < 1e-6)
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: vector.clipId)
        let timing = ClipSpeedTiming(speed: vector.speed, timeline: timeline, effects: ClipEffects.rendered(in: project, clipID: vector.clipId))
        let clock = try #require(ProjectClock.build(project).clockTime(key: mark.recordingKey ?? "", localSeconds: mark.sourceSeconds ?? -1))
        #expect(abs(timeline.sourceTime(timing.edited(time.rendered)) - clock) < 0.002)
        #expect(mark.resolvingMark(in: project)?.label(clip: vector.clip, words: "", change: nil) == vector.label)
    }

    /// One case of the pictures line (#114 I1): whether the connector takes images, which capture fails (-1 none, 99 all)
    /// and the pictures and positions the line reports, or -1 for no line.
    struct PictureCase: Sendable, CustomTestStringConvertible {
        let images: Bool, failing: Int, pictures: Int, positions: Int
        var testDescription: String { "images \(images), failing \(failing)" }
        static let all: [PictureCase] = [
            .init(images: true, failing: -1, pictures: 3, positions: 1),
            .init(images: true, failing: 99, pictures: 0, positions: 4),
            .init(images: true, failing: 1, pictures: 3, positions: 1),
            .init(images: false, failing: -1, pictures: -1, positions: -1),
        ]
    }

    /// #114 I1: past the limit, the line counts what really went: the pictures attached after the final check, and the other
    /// marks as positions. A failed capture counts as a position and leaves its place to the next mark (#114 PW5), and a
    /// connector that takes no images gets no such line.
    @Test(arguments: PictureCase.all)
    func pastTheLimitTheLineCountsWhatWent(_ row: PictureCase) async throws {
        struct Replay: Decodable { let steers: [AgentTurn.Request] }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark-steers.json"))
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked parts.")
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(row.images)
        let session = try syntheticSession(connector)
        let steers = replay.steers
        session.markedFrame = { aim in
            let fails = row.failing == 99 || row.failing >= 0 && steers[row.failing].aim.map { aim.isSameMark($0) } == true
            return fails ? nil : LLMImage(label: "Marked", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        }
        var capped: [[Int]] = []
        session.onPicturesCapped = { capped.append([$0, $1]) }
        var missing: [AgentAim] = []
        session.onPictureUnavailable = { missing.append($0) }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(steers[0].aim?.clipId))) }
        for await _ in entered { break }
        for steer in steers { await session.steer(steer) }
        release.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.images.count == (row.images ? max(row.pictures, 0) : 0))
        #expect(capped == (row.pictures < 0 ? [] : [[row.pictures, row.positions]]))
        #expect(missing.count == (row.images && row.failing >= 0 ? 1 : 0))
    }

    /// Four marked steers A–D on one clip: A sits on the frame the cut fixture removes, B, C and D later in the clip.
    private func fourMarks() throws -> (steers: [AgentTurn.Request], clipId: String, startWordId: String) {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let cut: Cut }
        let cut = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json")).cut
        let raw = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/agent-chat/replays/mark-steers.json")) as? [String: Any])
        var rows = try #require(raw["steers"] as? [[String: Any]])
        for index in rows.indices where index != 0 {
            var aim = try #require(rows[index]["aim"] as? [String: Any])
            aim["sourceSeconds"] = 7.5
            rows[index]["aim"] = aim
        }
        let steers = try JSONDecoder().decode([AgentTurn.Request].self, from: JSONSerialization.data(withJSONObject: rows))
        return (steers, cut.clipId, cut.startWordId)
    }

    /// A picture labelled with the mark it shows, A–E.
    private static func labelled(_ aim: AgentAim, in steers: [AgentTurn.Request]) -> LLMImage {
        let index = steers.firstIndex { $0.aim.map { aim.isSameMark($0) } == true } ?? 0
        return LLMImage(label: String(Array("ABCDE")[index]), mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
    }

    /// #114 PW5, K3: a picture whose mark is cut while the pictures are taken leaves its slot to the next mark, and only
    /// pictures that go out count as sent. Of four marks A–D, A's frame is cut during the third capture: B, C and D go.
    /// Restored and steered again in a later step, A sends its picture then.
    @Test func aCutMarkLeavesItsPictureToTheNextMark() async throws {
        let (steers, clipId, startWordId) = try fourMarks()
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked parts.")
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let (reading, readingStarted) = AsyncStream<Void>.makeStream()
        let (readDone, finishRead) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in
                readingStarted.yield(())
                for await _ in readDone { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        let before = session.project
        var captures = 0
        session.markedFrame = { [weak session] aim in
            captures += 1
            if captures == 3, let session {
                var project = session.project
                if let index = project.edits.clips.firstIndex(where: { $0.id == clipId }) {
                    project.edits.clips[index].startWordId = startWordId
                    session.updateProject(project)
                }
            }
            return Self.labelled(aim, in: steers)
        }
        var capped: [[Int]] = []
        session.onPicturesCapped = { capped.append([$0, $1]) }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(clipId))) }
        for await _ in entered { break }
        for steer in steers { await session.steer(steer) }
        release.yield(())
        for await _ in reading { break }
        var restored = session.project
        restored.edits = before.edits
        session.updateProject(restored)
        var again = steers[0]
        again.text = "And this one again."
        await session.steer(again)
        finishRead.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 3, "Chat stopped at \(session.status)")
        #expect(requests.count == 3 && requests[1].images.map(\.label) == ["B", "C", "D"])
        #expect(requests.count == 3 && requests[2].images.map(\.label) == ["A"])
        #expect(capped.isEmpty)
    }

    /// #114 K3: a retry refills a slot the same way. A, B and C go with the first request, which fails on the network; A's
    /// frame is cut while chat waits, so the retry sends B, C and D.
    @Test func aRetryAfterACutRefillsThePictureSlot() async throws {
        let (steers, clipId, startWordId) = try fourMarks()
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked parts.")
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, _ in throw LLMError.network },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let (waiting, wait) = AsyncStream<Void>.makeStream()
        let (resumed, resume) = AsyncStream<Void>.makeStream()
        let session = try syntheticSession(connector) { _ in
            wait.yield(())
            for await _ in resumed { break }
        }
        session.markedFrame = { aim in Self.labelled(aim, in: steers) }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(clipId))) }
        for await _ in entered { break }
        for steer in steers { await session.steer(steer) }
        release.yield(())
        for await _ in waiting { break }
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == clipId })
        project.edits.clips[index].startWordId = startWordId
        session.updateProject(project)
        resume.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 3, "Chat stopped at \(session.status)")
        #expect(requests.count == 3 && requests[1].images.map(\.label) == ["A", "B", "C"])
        #expect(requests.count == 3 && requests[2].images.map(\.label) == ["B", "C", "D"])
    }

    /// #114 L3: a mark a check found cut stays clip-only for the rest of the step. Five marks A–E: A, B and C go with the
    /// first request, which fails on the network. D's frame is cut during the wait, so the retry's check turns D's message
    /// into its clip; that retry fails too. D is restored and A cut during the next wait: the last retry sends B, C and E,
    /// and D still goes as its clip. Steered again, D sends its picture in the next step.
    @Test func aMarkCutAtACheckGetsNoPictureUntilItIsSteeredAgain() async throws {
        let (_, clipId, startWordId) = try fourMarks()
        // A sits on the frame a later start removes, D on one a sooner end removes; B, C and E are in between.
        let raw = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/agent-chat/replays/mark-steers.json")) as? [String: Any])
        var rows = try #require(raw["steers"] as? [[String: Any]])
        var fifth = rows[3]
        fifth["text"] = "And this one (5)."
        var fifthAim = try #require(fifth["aim"] as? [String: Any])
        var shape = try #require(fifthAim["shape"] as? [String: Any])
        shape["x"] = 0.5
        fifthAim["shape"] = shape
        fifth["aim"] = fifthAim
        rows.append(fifth)
        for index in rows.indices where index != 0 {
            var aim = try #require(rows[index]["aim"] as? [String: Any])
            aim["sourceSeconds"] = index == 3 ? 8.3 : 7.5
            rows[index]["aim"] = aim
        }
        let steers = try JSONDecoder().decode([AgentTurn.Request].self, from: JSONSerialization.data(withJSONObject: rows))
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked parts.")
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let (reading, readingStarted) = AsyncStream<Void>.makeStream()
        let (readDone, finishRead) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, _ in throw LLMError.network },
            { _, _ in throw LLMError.network },
            { _, model in
                readingStarted.yield(())
                for await _ in readDone { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let (waiting, wait) = AsyncStream<Void>.makeStream()
        let (resumed, resume) = AsyncStream<Void>.makeStream()
        let session = try syntheticSession(connector) { _ in
            wait.yield(())
            for await _ in resumed { break }
        }
        session.markedFrame = { aim in Self.labelled(aim, in: steers) }
        let index = try #require(session.project.edits.clips.firstIndex { $0.id == clipId })
        let end = session.project.edits.clips[index].endWordId
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(clipId))) }
        for await _ in entered { break }
        for steer in steers { await session.steer(steer) }
        release.yield(())
        for await _ in waiting { break }
        var project = session.project
        project.edits.clips[index].endWordId = "w15"
        session.updateProject(project)
        resume.yield(())
        for await _ in waiting { break }
        project = session.project
        project.edits.clips[index].endWordId = end
        project.edits.clips[index].startWordId = startWordId
        session.updateProject(project)
        resume.yield(())
        for await _ in reading { break }
        var again = steers[3]
        again.text = "And this one again."
        await session.steer(again)
        finishRead.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 5, "Chat stopped at \(session.status)")
        guard requests.count == 5 else { return }
        #expect(requests[1].images.map(\.label) == ["A", "B", "C"])
        #expect(requests[2].images.map(\.label) == ["A", "B", "C"])
        #expect(requests[3].images.map(\.label) == ["B", "C", "E"])
        // Only B, C and E still carry their marks' places; A and D go as their clip.
        #expect(requests[3].instruction.components(separatedBy: "\"sourceSeconds\"").count - 1 == 3)
        #expect(requests[4].images.map(\.label) == ["D"])
    }

    #if DEBUG
    /// #114 K2: the marks are checked after everything the request awaits. A steer moves the aim off the message's mark, and
    /// the mark's frame is cut while the next request is prepared: the message goes with its clip, with no shape, source
    /// time or picture, and the cut is told once.
    @Test func aCutWhileTheRequestIsPreparedIsChecked() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Brightened it.")
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        session.markedFrame = { _ in LLMImage(label: "Marked", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180) }
        var cuts: [AgentAim] = []
        session.onMarkCut = { cuts.append($0) }
        var preparations = 0
        session.preparingRequest = { [weak session] in
            preparations += 1
            guard preparations == 2, let session else { return }
            var project = session.project
            guard let index = project.edits.clips.firstIndex(where: { $0.id == replay.cut.clipId }) else { return }
            project.edits.clips[index].startWordId = replay.cut.startWordId
            session.updateProject(project)
        }
        let other = try #require(session.project.edits.clips.first { $0.id != replay.cut.clipId }?.id)
        let sending = Task { await session.send(replay.request) }
        for await _ in entered { break }
        await session.steer(.init(text: "Make it brighter.", aim: .clip(other)))
        release.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 2, "Chat stopped at \(session.status)")
        let instruction = try #require(requests.last?.instruction)
        let aim = try #require(try messageData(instruction)["aim"] as? [String: Any])
        #expect(aim["kind"] as? String == "clip" && aim["clipId"] as? String == replay.cut.clipId)
        #expect(aim["shape"] == nil)
        #expect(!instruction.contains("\"sourceSeconds\""))
        #expect(requests.last?.images.isEmpty == true)
        #expect(cuts == [.clip(replay.cut.clipId)])
    }
    #endif

    /// #114 J3: a message's own mark goes with it when a steer taken before the first request points elsewhere. The mark's
    /// picture can't be taken (its clip isn't in the viewer), so the message carries the mark's shape and source time, and
    /// "Claude gets the mark's position" is true.
    @Test func aMessagesMarkGoesWithItWhenASteerMovesTheAimFirst() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let mark = try #require(replay.request.aim)
        let doneStep = reply("Blurred it.")
        let connector = ScriptedConnector(script: [{ _, model in .init(object: doneStep, model: model, stop: .complete) }])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        session.markedFrame = { _ in nil }
        var missing: [AgentAim] = []
        session.onPictureUnavailable = { missing.append($0) }
        let other = try #require(session.project.edits.clips.first { $0.id != mark.clipId }?.id)
        // r16 (#112): a steer joins a run the session already owns; one sent while the request is still checked is a request
        // of its own. So the steer comes in the run's first notification, before its first request goes out.
        var steering: Task<String?, Never>?
        session.onChange = {
            guard steering == nil, !session.runningTurns.isEmpty else { return }
            steering = Task.immediate { @MainActor in await session.steer(.init(text: "Make it brighter.", aim: .clip(other))) }
        }
        await session.send(replay.request)
        _ = await steering?.value
        let requests = await connector.requests
        #expect(requests.count == 1, "Chat stopped at \(session.status)")
        let instruction = try #require(requests.first?.instruction)
        #expect(instruction.contains("Make it brighter."))
        let message = try messageData(instruction)
        #expect(message["text"] as? String == "Blur this.")
        let aim = try #require(message["aim"] as? [String: Any])
        let shape = try #require(aim["shape"] as? [String: Any])
        #expect(shape["x"] as? Double == 0.25 && shape["y"] as? Double == 0.125 && shape["w"] as? Double == 0.5 && shape["h"] as? Double == 0.25)
        #expect(aim["sourceSeconds"] as? Double == mark.sourceSeconds)
        #expect(missing.count == 1 && missing.first?.isSameMark(mark) == true)
    }

    /// #114 J3: a message whose mark is still the run's aim carries no aim of its own; the aim section has it.
    @Test func aMessageAimedAtItsOwnMarkCarriesNoSecondAim() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let doneStep = reply("Blurred it.")
        let connector = ScriptedConnector(script: [{ _, model in .init(object: doneStep, model: model, stop: .complete) }])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        session.markedFrame = { _ in nil }
        await session.send(replay.request)
        let instruction = try #require(await connector.requests.first?.instruction)
        #expect(try messageData(instruction)["aim"] == nil)
    }

    /// The current message's data, as the instruction carries it.
    private func messageData(_ instruction: String) throws -> [String: Any] {
        let lines = instruction.components(separatedBy: "\n")
        let heading = try #require(lines.firstIndex(of: "CURRENT USER MESSAGE AND CONTEXT (data)"))
        return try #require(JSONSerialization.jsonObject(with: Data(lines[heading + 1].utf8)) as? [String: Any])
    }

    /// #114 PM1, PW2: a picture notice is told once per step. The first request fails on the network, and the creator steers
    /// while chat waits to try again: the retry carries the same picture, so nothing is told after the steer.
    @Test func aPictureNoticeIsToldOnceAcrossANetworkRetry() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let blurred = reply("Blurred it.")
        let brightened = reply("Brightened it.")
        let connector = ScriptedConnector(script: [
            { _, _ in throw LLMError.network },
            { _, model in .init(object: blurred, model: model, stop: .complete) },
            { _, model in .init(object: brightened, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let (waiting, wait) = AsyncStream<Void>.makeStream()
        let (resumed, resume) = AsyncStream<Void>.makeStream()
        let session = try syntheticSession(connector) { _ in
            wait.yield(())
            for await _ in resumed { break }
        }
        session.markedFrame = { _ in nil }
        var told: [String] = []
        session.onPictureUnavailable = { _ in told.append("picture") }
        let sending = Task { await session.send(replay.request) }
        for await _ in waiting { break }
        await session.steer(.init(text: "Make it brighter."))
        told.append("steer")
        resume.yield(())
        await sending.value
        #expect(await connector.requests.count == 3, "Chat stopped at \(session.status)")
        #expect(told == ["picture", "steer"])
    }

    /// #114 J3, PM1: a retry counts what it carries. The mark's picture can't be taken; its frame is cut while chat waits to
    /// try again, then restored before the last try. The mark went as its clip from the cut on, so only the first request
    /// says Claude gets its position.
    @Test func aRetryAfterACutAndARestoreClaimsNoPosition() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let blurred = reply("Blurred it.")
        let connector = ScriptedConnector(script: [
            { _, _ in throw LLMError.network },
            { _, _ in throw LLMError.network },
            { _, model in .init(object: blurred, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let (waiting, wait) = AsyncStream<Void>.makeStream()
        let (resumed, resume) = AsyncStream<Void>.makeStream()
        let session = try syntheticSession(connector) { _ in
            wait.yield(())
            for await _ in resumed { break }
        }
        session.markedFrame = { _ in nil }
        var told: [String] = []
        session.onPictureUnavailable = { _ in told.append("picture") }
        session.onMarkCut = { _ in told.append("cut") }
        let sending = Task { await session.send(replay.request) }
        for await _ in waiting { break }
        let before = session.project
        var project = before
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        resume.yield(())
        for await _ in waiting { break }
        project = session.project
        project.edits = before.edits
        session.updateProject(project)
        resume.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 3, "Chat stopped at \(session.status)")
        #expect(told == ["picture", "cut"])
        #expect(requests.last?.instruction.contains("\"sourceSeconds\"") == false)
    }

    /// #114 I4: notices about a request are told only when it goes out. A steer whose mark was cut, ahead of a marked steer
    /// whose picture is still being taken when the creator stops: both are quoted, and nothing says either went out.
    @Test func noticesAboutARequestStoppedBeforeItLeavesAreDropped() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked screen.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        var told: [String] = []
        session.onMarkCut = { _ in told.append("cut") }
        session.onPictureUnavailable = { _ in told.append("unavailable") }
        session.onPicturesCapped = { _, _ in told.append("capped") }
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return image
        }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.cut.clipId))) }
        for await _ in entered { break }
        await session.steer(replay.request)
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        let valid = try #require(AgentAim.mark(replay.cut.clipId, seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)),
                                               project: session.project))
        await session.steer(.init(text: "Blur that.", aim: valid))
        release.yield(())
        for await _ in framing { break }
        session.stop()
        finishFrame.yield(())
        await sending.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        #expect(told.isEmpty)
        let notices = quoted(session)
        #expect(notices == [AgentChatSession.notSentNotice([replay.request.text, "Blur that."])])
    }

    @Test func markedSteersInOneStepEachSendTheirPictureInOrder() async throws {
        struct Case: Decodable { let steers: Int; let pictures: Int; let capped: Bool; let again: [Int]; let againPictures: [Int] }
        struct Replay: Decodable { let maxPictures: Int; let steers: [AgentTurn.Request]; let cases: [Case] }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark-steers.json"))
        #expect(AgentChatSession.maxMarkPictures == replay.maxPictures)
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked parts.")
        func label(_ aim: AgentAim?) -> String { "Marked \(aim?.shape?.region?.x ?? -1)" }
        for vector in replay.cases {
            let (entered, started) = AsyncStream<Void>.makeStream()
            let (released, release) = AsyncStream<Void>.makeStream()
            // Steps 2 and 3 each wait while the test steers: the batch, then the same marks again.
            let held: ScriptedConnector.Reply = { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            }
            let connector = ScriptedConnector(script: [
                { _, model in .init(object: readStep, model: model, stop: .complete) }, held, held,
                { _, model in .init(object: doneStep, model: model, stop: .complete) }
            ])
            await connector.setImageSupport(true)
            let session = try syntheticSession(connector)
            session.markedFrame = { aim in LLMImage(label: label(aim), mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180) }
            var capped: [[Int]] = []
            session.onPicturesCapped = { capped.append([$0, $1]) }
            let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.steers[0].aim?.clipId))) }
            var waits = entered.makeAsyncIterator()
            _ = await waits.next()
            for steer in replay.steers.prefix(vector.steers) { await session.steer(steer) }
            release.yield(())
            _ = await waits.next()
            for index in vector.again { await session.steer(replay.steers[index]) }
            release.yield(())
            await sending.value
            let requests = await connector.requests
            #expect(requests.count == 4, "Chat stopped at \(session.status)")
            #expect(requests.dropFirst(2).first?.images.map(\.label) == replay.steers.prefix(vector.pictures).map { label($0.aim) })
            #expect(requests.last?.images.map(\.label) == vector.againPictures.map { label(replay.steers[$0].aim) })
            // Past the limit, the line counts what went: the pictures, and the other marks as positions (#114 I1).
            #expect(capped == (vector.capped ? [[vector.pictures, vector.steers - vector.pictures]] : []))
        }
    }

    @Test func queuedSteerRechecksItsMarkWhenItGoesOut() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let askStep = reply("Which part should I blur?")
        let connector = ScriptedConnector(script: [
            { _, model in .init(object: readStep, model: model, stop: .complete) },
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: askStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        session.markedFrame = { _ in Issue.record("A cut mark should not read a frame"); return nil }
        var cuts: [AgentAim] = []
        session.onMarkCut = { cuts.append($0) }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.cut.clipId))) }
        for await _ in entered { break }
        await session.steer(replay.request)
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        release.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 3, "Chat stopped at \(session.status)")
        let steered = requests.last?.instruction ?? ""
        #expect(requests.last?.images.isEmpty == true)
        let steer = steered.components(separatedBy: "The user added while you worked:\n").last?.components(separatedBy: "\n\n").first ?? ""
        #expect(!steered.contains("\"kind\":\"mark\""))
        #expect(steer.contains("Blur this."))
        #expect(!steer.contains("\"shape\""))
        #expect(!steer.contains("\"sourceSeconds\""))
        #expect(cuts == [.clip(replay.cut.clipId)])
    }

    @MainActor private final class SessionProbe { var session: AgentChatSession? }

    /// A request queued behind its clip's running turn re-checks its mark when it starts, not when it was queued (#111 under
    /// #112's scheduler): the turn already names the clip while its request is out, with no picture or coordinates.
    @Test func aQueuedRequestRechecksItsMarkWhenItStarts() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let probe = SessionProbe()
        let seenAim = Mutex<AgentAim.Kind?>(nil)
        let tidied = reply("Tidied the clip.")
        let asked = reply("Which part should I blur?")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: tidied, model: model, stop: .complete)
            },
            { _, model in
                let kind = await MainActor.run { probe.session?.project.agentThread?.turns.last?.request.aim?.kind }
                seenAim.withLock { $0 = kind }
                return .init(object: asked, model: model, stop: .complete)
            }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        probe.session = session
        session.markedFrame = { _ in Issue.record("A cut mark should not read a frame"); return nil }
        var cuts = 0
        session.onMarkCut = { _ in cuts += 1 }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: .clip(replay.cut.clipId))) }
        for await _ in entered { break }
        await session.send(replay.request)
        #expect(session.project.agentThread?.turns.last?.state == .queued)
        #expect(session.project.agentThread?.turns.last?.request.aim?.kind == .mark)
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        release.yield(())
        await sending.value
        await session.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 2, "Chat stopped at \(session.status)")
        #expect(seenAim.withLock { $0 } == .clip)
        #expect(requests.last?.images.isEmpty == true)
        #expect(requests.last?.instruction.contains("\"kind\":\"mark\"") == false)
        #expect(session.project.agentThread?.turns.last?.request.aim == .clip(replay.cut.clipId))
        #expect(cuts == 1)
    }

    @Test func markCutDuringANetworkRetryIsDroppedFromTheRetry() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let askStep = reply("Which part should I blur?")
        let connector = ScriptedConnector(script: [
            { _, _ in throw LLMError.network },
            { _, model in .init(object: askStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let (waiting, wait) = AsyncStream<Void>.makeStream()
        let (resumed, resume) = AsyncStream<Void>.makeStream()
        let session = try syntheticSession(connector) { _ in
            wait.yield(())
            for await _ in resumed { break }
        }
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { _ in image }
        var cuts: [AgentAim] = []
        session.onMarkCut = { cuts.append($0) }
        let sending = Task { await session.send(replay.request) }
        // The first request fails on the network; the marked frame is cut while chat waits to try again.
        for await _ in waiting { break }
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        resume.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 2, "Chat stopped at \(session.status)")
        #expect(requests.first?.images == [image])
        #expect(requests.last?.images.isEmpty == true)
        #expect(requests.last?.instruction.contains("\"kind\":\"mark\"") == false)
        #expect(requests.last?.instruction.contains("\"sourceSeconds\"") == false)
        #expect(cuts == [.clip(replay.cut.clipId)])
    }

    /// r18 V2: a question saves the aim its request went out with. The marked frame is cut while step 1 is on its way, or
    /// while chat waits to try step 1 again; the request that asks carries the clip, and the saved question says the clip too.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func aQuestionSavesTheAimItsRequestWentOutWith(retry: Bool) async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let asking: JSONValue = .object([
            "say": .string("Which part?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Which part should I blur?"), "answers": .array([.string("The face"), .string("The logo")])]),
        ])
        let looking = reply("Looking at the frame.", done: false)
        let (waiting, wait) = AsyncStream<Void>.makeStream()
        let (resumed, resume) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                if retry { throw LLMError.network }
                wait.yield(())
                for await _ in resumed { break }
                return .init(object: looking, model: model, stop: .complete)
            },
            { _, model in .init(object: asking, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector) { _ in
            guard retry else { return }
            wait.yield(())
            for await _ in resumed { break }
        }
        session.markedFrame = { _ in
            LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        }
        let sending = Task { await session.send(replay.request) }
        // Step 1 is on its way (or failed on the network and waits to try again) when the marked frame is cut.
        for await _ in waiting { break }
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        resume.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 2, "Chat stopped at \(session.status)")
        #expect(requests.first?.instruction.contains("\"kind\":\"mark\"") == true)
        #expect(requests.last?.instruction.contains("\"kind\":\"mark\"") == false)
        #expect(session.openQuestions.count == 1)
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.request.aim == .clip(replay.cut.clipId))
    }

    /// r16 (decision 3): the marks are checked again after their pictures are taken and the request is built at once, with
    /// no rebuild after (#112's stale build is gone). A mark cut while its own picture is taken goes out as its clip.
    @Test func aMarkCutWhileItsPictureIsTakenGoesOutAsItsClip() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let connector = ScriptedConnector(replies: [reply("Which part should I blur?")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        var trimmed = session.project
        let index = try #require(trimmed.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        trimmed.edits.clips[index].startWordId = replay.cut.startWordId
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        // The frame decodes; the creator trims it out before the marks are checked again.
        session.markedFrame = { [weak session] _ in
            session?.updateProject(trimmed)
            return image
        }
        var cuts = 0
        session.onMarkCut = { _ in cuts += 1 }

        await session.send(replay.request)
        let requests = await connector.requests
        #expect(requests.count == 1, "Chat stopped at \(session.status)")
        #expect(requests.first?.images.isEmpty == true)
        #expect(requests.first?.instruction.contains("\"kind\":\"mark\"") == false)
        #expect(requests.first?.instruction.contains("\"sourceSeconds\"") == false)
        #expect(cuts == 1)
    }

    @Test func markWhoseFrameWasCutIsDroppedAndNoImageGoesOut() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let connector = ScriptedConnector(replies: [reply("Which part should I blur?")])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        var project = session.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        session.updateProject(project)
        session.markedFrame = { _ in Issue.record("A cut mark should not read a frame"); return nil }
        #expect(replay.request.aim?.resolvingMark(in: session.project) == nil)
        await session.send(replay.request)
        let prompt = try #require(await connector.requests.first, "Chat stopped at \(session.status)")
        #expect(prompt.images.isEmpty)
        #expect(!prompt.instruction.contains("\"kind\":\"mark\""))
        #expect(session.project.agentThread?.turns.last?.request.aim == .clip(replay.cut.clipId))
    }

    @Test func markedZoomPunchInAndBRollSaveAndReopenWithTheirRegion() async throws {
        struct Placed: Decodable { let recordingHash: String; let companion: MediaReference; let call: JSONValue }
        struct Replay: Decodable { let request: AgentTurn.Request; let region: ClipEffect.Rect; let placed: Placed }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let connector = ScriptedConnector(replies: [reply("Placed on the marked screen.", calls: [replay.placed.call])])
        let session = try syntheticSession(connector)
        var project = try ContextDemoProject.upgradeToV4(session.project)
        project.media.source.recordingHash = replay.placed.recordingHash
        project.media.additionalSources = [replay.placed.companion]
        session.updateProject(project)
        await session.send(replay.request)
        #expect(session.project.motionCues.map(\.region) == [replay.region, replay.region], "\(String(describing: session.project.agentThread?.turns.last?.check))")
        #expect(session.project.media.footage.map(\.region) == [replay.region])
        let reopened = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(reopened.motionCues.map(\.region) == [replay.region, replay.region])
        #expect(reopened.media.footage.map(\.region) == [replay.region])
        // Marked regions are v10 fields (ADR-R61); v11 is only for scenes and generated sounds (ADR-R64).
        #expect(reopened.schemaVersion == ProjectMigrations.agentFieldsVersion)
    }

    @Test(arguments: [2, 3]) func refusesOutsideAimAndAppliesTheCorrection(_ requestIndex: Int) async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-proposals.json"))
        let requests = try JSONDecoder().decode([AgentTurn.Request].self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim.json"))
        let connector = ScriptedConnector(replies: [reply("Checking.", done: false, calls: [fixture[ai: "outside"]]),
            reply("Correcting.", done: false, calls: [fixture[ai: "inside"]]), reply("Done.")])
        let session = try syntheticSession(connector)
        await session.send(requests[requestIndex])
        let turn = try #require(session.project.agentThread?.turns.first)
        let prompts = await connector.requests
        let reason = try #require(fixture[ai: "refusal"].aiString)
        #expect(turn.steps.first?.ok == false)
        #expect(prompts[1].instruction.contains(reason))
        #expect(turn.steps.last?.ok == true)
        #expect(session.project.edits.corrections["w17"] == nil)
        #expect(session.project.edits.corrections["w11"] == "orbit")
    }

    @Test func narrowAimRefusesTheWholeClipKitEvenWithAnInScopeEdit() async throws {
        let fixture = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/aim-proposals.json")
        let requests = try FixtureLoader.decode([AgentTurn.Request].self, at: "fixtures/agent-chat/replays/aim.json")
        let kits = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        var request = requests[3]
        request.styleKit = try JSONDecoder().decode(StyleKit.self, from: kits[ai: "request"][ai: "styleKit"].aiEncoded())
        let connector = ScriptedConnector(replies: [reply("Checking.", calls: [fixture[ai: "inside"]])])
        let session = try syntheticSession(connector)
        await session.send(request)
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.steps.first?.ok == false)
        #expect(turn.steps.first?.digest.contains("Outside what the creator pointed at") == true)
        #expect(turn.changes.isEmpty)
        #expect(session.project.styleKit == nil)
        #expect(session.project.edits.corrections["w11"] == nil)
    }

    @Test func rangeAimDoesNotDriftAfterAnInScopeCut() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let request = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "request"]))
        let connector = ScriptedConnector(replies: [reply("Cutting.", done: false, calls: [fixture[ai: "cut"]]),
            reply("Correcting.", done: false, calls: [fixture[ai: "outside"]]), reply("Done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(request)
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.steps.map(\.ok) == [true, false])
        #expect(session.project.edits.corrections["w3"] == nil)
    }

    /// r19 W1, replacing #114 I7 (its step-start save is gone): a steer reaches the saved row only with the request that
    /// carries it. Every save of the running row before that request goes out keeps the aim that went out, though the
    /// pending steer's range already refuses the step loop's correction; the step that takes the steer moves the row, and
    /// the finished row keeps it (the positive control).
    /// r20 (Z1, X1): the gate commits a delivered steer's aim to the row before its request goes out. While that request is
    /// with the agent, the row says the steer's clip, the steered clip's open question is closed, the run blocks that clip,
    /// and a snapshot taken for Undo then holds the delivered aim.
    /// r20 (Z4, X6): an answer that went out keeps its question answered. Clip 1's question is answered; while the answer's
    /// first step is out, a steer moves the run to Clip 2, goes out with step 2 and the run finishes. Clip 1's card stays
    /// closed, and a second answer to it is an ordinary request that carries no question.
    @Test(.timeLimit(.minutes(5))) func anAnswerThatWentOutKeepsItsQuestionClosedAfterASteerMovesItsRow() async throws {
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let reading = reply("Reading.", done: false, calls: [read]), done = reply("Done.")
        let (first, firstStarted) = AsyncStream<Void>.makeStream()
        let (firstReleased, releaseFirst) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in .init(object: asking, model: model, stop: .complete) },
            { _, model in
                firstStarted.yield(())
                for await _ in firstReleased { break }
                return .init(object: reading, model: model, stop: .complete)
            },
            { _, model in .init(object: done, model: model, stop: .complete) },
            { _, model in .init(object: done, model: model, stop: .complete) },
        ])
        let session = try syntheticSession(connector)
        await session.send(.init(text: "Which tone should the ending have?", aim: .clip("clip-9a0b")))
        let card = try #require(session.openQuestions.first)
        let answering = Task { await session.send(.init(text: "Crisp", aim: .clip("clip-9a0b")), answering: card.turn) }
        for await _ in first { break }
        #expect(await connector.requests.last?.instruction.contains("You asked:") == true)
        #expect(await session.steer(.init(text: "Do the other clip too.", aim: .clip("clip-2f1c"))) == nil)
        releaseFirst.yield(())
        releaseFirst.finish()
        await answering.value
        await session.waitUntilIdle()
        let answer = try #require(session.project.agentThread?.turns.first { $0.request.text == "Crisp" })
        #expect(answer.request.aim == .clip("clip-2f1c"))
        #expect(await connector.requests.count == 3)
        #expect(!session.openQuestions.contains { $0.turn == card.turn })
        await session.send(.init(text: "Warm", aim: .clip("clip-9a0b")), answering: card.turn)
        await session.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 4)
        #expect(requests.last?.instruction.contains("You asked:") == false)
        #expect(session.openQuestions.isEmpty)
    }

    @Test(.timeLimit(.minutes(5))) func aDeliveredSteerIsOnTheRowWhileItsRequestIsOut() async throws {
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let reading = reply("Reading.", done: false, calls: [read]), done = reply("Done.")
        let (first, firstStarted) = AsyncStream<Void>.makeStream()
        let (firstReleased, releaseFirst) = AsyncStream<Void>.makeStream()
        let (second, secondStarted) = AsyncStream<Void>.makeStream()
        let (secondReleased, releaseSecond) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in .init(object: asking, model: model, stop: .complete) },
            { _, model in
                firstStarted.yield(())
                for await _ in firstReleased { break }
                return .init(object: reading, model: model, stop: .complete)
            },
            { _, model in
                secondStarted.yield(())
                for await _ in secondReleased { break }
                return .init(object: done, model: model, stop: .complete)
            },
        ])
        let session = try syntheticSession(connector)
        await session.send(.init(text: "Which tone should the ending have?", aim: .clip("clip-9a0b")))
        let card = try #require(session.openQuestions.first)
        let sending = Task { await session.send(.init(text: "Tighten this clip.", aim: .clip("clip-2f1c"))) }
        for await _ in first { break }
        #expect(await session.steer(.init(text: "Also trim the ending.", aim: .clip("clip-9a0b"))) == nil)
        releaseFirst.yield(())
        for await _ in second { break }
        // Inside the second send: the steer went out with it.
        let rowID = try #require(session.project.agentThread?.turns.last { $0.state == .running }?.id)
        func row(_ project: Project) -> AgentTurn? { project.agentThread?.turns.first { $0.id == rowID } }
        #expect(row(session.project)?.request.aim == .clip("clip-9a0b"))
        #expect(!session.openQuestions.contains { $0.turn == card.turn })
        #expect(session.hasRunningRequests(in: .clip("clip-9a0b")))
        #expect(session.runningTurns.map(\.scope) == [.clip("clip-9a0b")])
        // A hand edit now: the snapshot Undo restores is the project before it.
        let snapshot = session.project
        var edited = session.project
        let index = try #require(edited.agentThread?.turns.firstIndex { $0.id == rowID })
        edited.agentThread?.turns[index].events.append(.init(kind: .hand, undoName: "Cut word", target: "Clip 1", at: Date()))
        session.updateProject(edited)
        #expect(row(snapshot)?.request.aim == .clip("clip-9a0b"))
        session.updateProject(snapshot)
        #expect(row(session.project)?.request.aim == .clip("clip-9a0b"))
        #expect(!session.openQuestions.contains { $0.turn == card.turn })
        releaseSecond.yield(())
        await sending.value
        #expect(row(session.project)?.request.aim == .clip("clip-9a0b"))
        #expect(session.openQuestions.isEmpty)
    }

    /// r21 (A4, AA5): the gate checks the row as it is, not only the aim it saved. A run on one clip (A) is steered to another
    /// (B), which step 2 commits and sends. While step 2 is out, an Undo restores the row from before, still on A. The next
    /// gate sends B again, after a progress-only reply or a network retry, and puts B back on the row first: while send 3 is
    /// out the row says B. When B no longer fits (many selected words, in a thread filled meanwhile), that gate refuses it.
    @Test(.timeLimit(.minutes(5)), arguments: ["progress", "retry", "full"])
    func aGateAfterUndoPutsTheDeliveredAimBackOnTheRow(next: String) async throws {
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let reading = reply("Reading.", done: false, calls: [read]), working = reply("Working.", done: false), done = reply("Done.")
        let (first, firstStarted) = AsyncStream<Void>.makeStream()
        let (firstReleased, releaseFirst) = AsyncStream<Void>.makeStream()
        let (second, secondStarted) = AsyncStream<Void>.makeStream()
        let (secondReleased, releaseSecond) = AsyncStream<Void>.makeStream()
        let (third, thirdStarted) = AsyncStream<Void>.makeStream()
        let (thirdReleased, releaseThird) = AsyncStream<Void>.makeStream()
        let retry = next == "retry"
        let connector = ScriptedConnector(script: [
            { _, model in
                firstStarted.yield(())
                for await _ in firstReleased { break }
                return .init(object: reading, model: model, stop: .complete)
            },
            { _, model in
                secondStarted.yield(())
                for await _ in secondReleased { break }
                if retry { throw LLMError.network }
                return .init(object: working, model: model, stop: .complete)
            },
            { _, model in
                thirdStarted.yield(())
                for await _ in thirdReleased { break }
                return .init(object: done, model: model, stop: .complete)
            },
        ])
        let session = try syntheticSession(connector) { _ in }
        let steered: AgentAim = next == "full" ? .words("rec", ids: (0..<4000).map { String(format: "word-%05d", $0) }) : .clip("clip-9a0b")
        let sending = Task { await session.send(.init(text: "Tighten this clip.", aim: .clip("clip-2f1c"))) }
        for await _ in first { break }
        let rowID = try #require(session.project.agentThread?.turns.last?.id)
        func rowAim() -> AgentAim? { session.project.agentThread?.turns.first { $0.id == rowID }?.request.aim }
        var snapshot = session.project
        #expect(await session.steer(.init(text: "Work here instead.", aim: steered)) == nil)
        releaseFirst.yield(())
        for await _ in second { break }
        #expect(rowAim() == steered)
        // Undo restores the row from before the steer went out.
        if next == "full", var thread = snapshot.agentThread {
            var pad = AgentTurn(id: "pad", createdAt: Date(timeIntervalSince1970: 1), request: .init(text: ""),
                                connector: "claude-code", model: "fixture", summary: "Padded.", state: .pending)
            pad.completedAt = pad.createdAt
            thread.turns.insert(pad, at: 0)
            let size = try AgentThreadWire.size(thread)
            thread.turns[0].request.text = String(repeating: "x", count: AgentThreadWire.maxBytes - 1024 - size)
            snapshot.agentThread = thread
        }
        session.updateProject(snapshot)
        #expect(rowAim() == .clip("clip-2f1c"))
        releaseSecond.yield(())
        releaseSecond.finish()
        if next == "full" {
            // Nothing should be waiting on send 3; release it anyway so a regression fails instead of hanging.
            releaseThird.yield(())
            releaseThird.finish()
            await sending.value
            await session.waitUntilIdle()
            #expect(await connector.requests.count == 2)
            if case .failed(let reason) = session.status { #expect(reason == AgentChatSession.chatFullReason) } else {
                Issue.record("Expected the chat-full failure, got \(session.status)")
            }
            #expect(try AgentThreadWire.size(#require(session.project.agentThread)) <= AgentThreadWire.maxBytes)
            #expect(throws: Never.self) { try ProjectJSON.encode(session.project) }
            releaseFirst.finish()
            releaseThird.finish()
            return
        }
        for await _ in third { break }
        // Inside send 3: the row carries the aim that is out again.
        #expect(rowAim() == steered)
        releaseThird.yield(())
        releaseThird.finish()
        releaseFirst.finish()
        await sending.value
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 3)
    }

    /// r21 (A2; AA1, BB6): a request refused at its first gate never went out, so it comes back itself. A marked request is
    /// admitted; while its picture is taken the thread fills to its limit and a cut before the frame moves the mark from 0.8 s
    /// to 0.64 s, one byte more than the chat has. Nothing reaches the agent, the request is quoted once with the chat-full
    /// reason and its row, the row keeps the aim it was admitted with, and the project still encodes.
    @Test(.timeLimit(.minutes(5))) func aRequestRefusedAtItsFirstGateIsQuotedItself() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        // The frame sits at 0.8 s on its clip; once the earlier word is cut it sits at 0.64 s, one byte longer.
        let json = try #require(String(data: JSONEncoder().encode(fixture[ai: "request"]), encoding: .utf8))
        #expect(json.contains(#""sourceSeconds":6.5"#))
        let marked = try JSONDecoder().decode(AgentTurn.Request.self,
                                              from: Data(json.replacingOccurrences(of: #""sourceSeconds":6.5"#, with: #""sourceSeconds":6.58"#).utf8))
        let blurred = reply("Blurred.")
        let connector = ScriptedConnector(script: [{ _, model in .init(object: blurred, model: model, stop: .complete) }])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        var admitted: AgentAim?
        session.markedFrame = { _ in
            // While the picture is taken: the thread fills to its limit and a cut before the frame moves the mark.
            guard var thread = session.project.agentThread else { return nil }
            admitted = thread.turns.last?.request.aim
            var pad = AgentTurn(id: "pad", createdAt: Date(timeIntervalSince1970: 1), request: .init(text: ""),
                                connector: "claude-code", model: "fixture", summary: "Padded.", state: .pending)
            pad.completedAt = pad.createdAt
            thread.turns.insert(pad, at: 0)
            let size = (try? AgentThreadWire.size(thread)) ?? 0
            thread.turns[0].request.text = String(repeating: "x", count: AgentThreadWire.maxBytes - size)
            var project = session.project
            project.agentThread = thread
            project.edits.cutWordIds.append("w11")
            session.updateProject(project)
            return nil
        }
        await session.send(marked)
        await session.waitUntilIdle()
        #expect(admitted != nil)
        #expect(await connector.requests.isEmpty)
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [marked.text])
        #expect(refused.map(\.reason) == [AgentChatSession.chatFullReason])
        let final = try #require(session.project.agentThread)
        let row = try #require(final.turns.first { $0.request.text == marked.text })
        #expect(refused.map(\.sourceTurnID) == [row.id])
        #expect(row.request.aim == admitted)
        #expect(try AgentThreadWire.size(final) <= AgentThreadWire.maxBytes)
        #expect(throws: Never.self) { try ProjectJSON.encode(session.project) }
    }

    #if DEBUG
    /// r20 (Z6; WRITERS1, WRITERS3): a run on Clip 1 is steered with a Clip 2 mark and with words of no aim, both too large
    /// for the chat to keep as requests of their own. Step two fails before it goes out. Its row says Clip 1 and the steers
    /// are quoted: the mark keeps its own aim and the words take the row's, so Edit sends each where it was meant.
    @Test(.timeLimit(.minutes(5))) func aFailedStepHandsBackItsSteersWithTheRowsOwnClip() async throws {
        struct HostDidNotStart: Error {}
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let padding = String(repeating: "a", count: 2 * 1024 * 1024)
        var marked = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "request"]))
        marked.text += padding
        let words = AgentTurn.Request(text: "And the music." + padding)
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let reading = reply("Reading.", done: false, calls: [read])
        let (first, firstStarted) = AsyncStream<Void>.makeStream()
        let (firstReleased, releaseFirst) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                firstStarted.yield(())
                for await _ in firstReleased { break }
                return .init(object: reading, model: model, stop: .complete)
            },
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        session.markedFrame = { _ in nil }
        var builds = 0
        session.preparingRequest = {
            builds += 1
            if builds == 2 { throw HostDidNotStart() }
        }
        let sending = Task { await session.send(.init(text: "Tighten this clip.", aim: .clip("clip-9a0b"))) }
        for await _ in first { break }
        #expect(await session.steer(marked) == nil)
        #expect(await session.steer(words) == nil)
        releaseFirst.yield(())
        releaseFirst.finish()
        await sending.value
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 1)
        let row = try #require(session.project.agentThread?.turns.first { $0.request.text == "Tighten this clip." })
        #expect(row.state == .failed)
        #expect(row.request.aim == .clip("clip-9a0b"))
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [marked.text, words.text])
        #expect(refused.map(\.request.aim) == [marked.aim, .clip("clip-9a0b")])
    }
    #endif

    #if DEBUG
    /// r20 (Z1, X3): with the thread a few hundred bytes under its 2 MiB limit and nothing left to give way, a steer whose
    /// aim (many selected words) can't fit on the row is refused at the gate: its step never goes out, the steer comes back
    /// with the chat-full reason, the row keeps its aim, and the project still encodes.
    @Test(.timeLimit(.minutes(5))) func aSteerWhoseAimCantFitIsRefusedBeforeItGoesOut() async throws {
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let reading = reply("Reading.", done: false, calls: [read]), done = reply("Done.")
        let (first, firstStarted) = AsyncStream<Void>.makeStream()
        let (firstReleased, releaseFirst) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                firstStarted.yield(())
                for await _ in firstReleased { break }
                return .init(object: reading, model: model, stop: .complete)
            },
            { _, model in .init(object: done, model: model, stop: .complete) },
        ])
        let session = try syntheticSession(connector)
        var builds = 0
        // Right before the steered step's gate, a pending row fills the thread to 400 bytes under the limit.
        session.preparingRequest = {
            builds += 1
            guard builds == 2, var thread = session.project.agentThread else { return }
            var pad = AgentTurn(id: "pad", createdAt: Date(timeIntervalSince1970: 1), request: .init(text: ""),
                                connector: "claude-code", model: "fixture", summary: "Padded.", state: .pending)
            pad.completedAt = pad.createdAt
            thread.turns.insert(pad, at: 0)
            let size = try AgentThreadWire.size(thread)
            thread.turns[0].request.text = String(repeating: "x", count: AgentThreadWire.maxBytes - 400 - size)
            var project = session.project
            project.agentThread = thread
            session.updateProject(project)
        }
        let sending = Task { await session.send(.init(text: "Tighten this clip.", aim: .clip("clip-2f1c"))) }
        for await _ in first { break }
        let words = AgentAim.words("rec", ids: (0..<4000).map { String(format: "word-%05d", $0) })
        #expect(await session.steer(.init(text: "Tighten these words.", aim: words)) == nil)
        releaseFirst.yield(())
        await sending.value
        await session.waitUntilIdle()
        session.preparingRequest = nil
        #expect(builds == 2)
        #expect(await connector.requests.count == 1)
        #expect(session.takeRefusedRequests().map { [$0.request.text, $0.reason] } == [["Tighten these words.", AgentChatSession.chatFullReason]])
        let thread = try #require(session.project.agentThread)
        #expect(thread.turns.first { $0.id == "pad" } != nil)
        #expect(thread.turns.last?.request.aim == .clip("clip-2f1c"))
        #expect(try AgentThreadWire.size(thread) <= AgentThreadWire.maxBytes)
        #expect(throws: Never.self) { try ProjectJSON.encode(session.project) }
    }

    /// r21 AA7 (r20 Z1): a steer's larger aim fits at the gate and its step goes out, then the turn's final summary can't
    /// fit. The terminal save falls back to settling the row, which keeps the committed aim, and the session's project
    /// still encodes.
    @Test(.timeLimit(.minutes(5))) func aHandoffThatFitsThenAnOversizedSummaryStillEncodes() async throws {
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let reading = reply("Reading.", done: false, calls: [read])
        // Within the reply's 600-character say, but over 1.7 KB saved.
        let done = reply("Tightened every word. " + String(repeating: "€", count: 570))
        let (first, firstStarted) = AsyncStream<Void>.makeStream()
        let (firstReleased, releaseFirst) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                firstStarted.yield(())
                for await _ in firstReleased { break }
                return .init(object: reading, model: model, stop: .complete)
            },
            { _, model in .init(object: done, model: model, stop: .complete) },
        ])
        let session = try syntheticSession(connector)
        let words = AgentAim.words("rec", ids: (0..<400).map { String(format: "word-%05d", $0) })
        var builds = 0
        // Right before the steered step's gate, a pending row leaves room for the steer's aim and 200 bytes more.
        session.preparingRequest = {
            builds += 1
            guard builds == 2, var thread = session.project.agentThread, let row = thread.turns.indices.last else { return }
            var aimed = thread
            aimed.turns[row].request.aim = words
            let growth = try AgentThreadWire.size(aimed) - AgentThreadWire.size(thread)
            var pad = AgentTurn(id: "pad", createdAt: Date(timeIntervalSince1970: 1), request: .init(text: ""),
                                connector: "claude-code", model: "fixture", summary: "Padded.", state: .pending)
            pad.completedAt = pad.createdAt
            thread.turns.insert(pad, at: 0)
            let size = try AgentThreadWire.size(thread)
            thread.turns[0].request.text = String(repeating: "x", count: AgentThreadWire.maxBytes - growth - 200 - size)
            var project = session.project
            project.agentThread = thread
            session.updateProject(project)
        }
        let sending = Task { await session.send(.init(text: "Tighten this clip.", aim: .clip("clip-2f1c"))) }
        for await _ in first { break }
        #expect(await session.steer(.init(text: "Tighten these words.", aim: words)) == nil)
        releaseFirst.yield(())
        await sending.value
        await session.waitUntilIdle()
        session.preparingRequest = nil
        #expect(builds == 2)
        // The handoff went out with the steer.
        #expect(await connector.requests.count == 2)
        #expect(session.takeRefusedRequests().isEmpty)
        let thread = try #require(session.project.agentThread)
        let row = try #require(thread.turns.last)
        #expect(row.request.aim == words)
        #expect(!row.summary.contains("Tightened every word."))
        #expect(try AgentThreadWire.size(thread) <= AgentThreadWire.maxBytes)
        #expect(throws: Never.self) { try ProjectJSON.encode(session.project) }
    }
    #endif

    @Test func aSteerReachesTheSavedRowOnlyWithTheRequestThatCarriesIt() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let range = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "request"]))
        let clipID = try #require(range.aim?.clipId)
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
            func set() { lock.lock(); value = true; lock.unlock() }
        }
        let carried = Flag(), firstReplied = Flag()
        let steerText = "Keep it inside this range."
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let correcting = reply("Correcting.", done: false, calls: [fixture[ai: "outside"]]), done = reply("Done.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                firstReplied.set()
                return .init(object: correcting, model: model, stop: .complete)
            },
            { request, model in
                if request.instruction.contains(steerText) { carried.set() }
                return .init(object: done, model: model, stop: .complete)
            }
        ])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        var early: [AgentAim?] = []
        session.onChange = {
            guard let turn = session.project.agentThread?.turns.first, turn.state == .running else { return }
            // The steer may move the row's aim only at the gate of the next request, the one that carries it, which can't
            // come before the first reply is back. The test doesn't wait for that request's closure: the session tells the chat
            // once the send is under way, and on a busy runner that notice can run before the connector reaches the closure.
            if turn.request.aim != .moment(clipID, seconds: 10), !firstReplied.isSet { early.append(turn.request.aim) }
        }
        let sending = Task { await session.send(.init(text: "Edit this moment.", aim: .moment(clipID, seconds: 10))) }
        for await _ in entered { break }
        await session.steer(.init(text: steerText, aim: range.aim))
        release.yield(())
        await sending.value
        #expect(early.isEmpty, "Saved before it went out: \(early)")
        #expect(carried.isSet)
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.steps.map(\.ok) == [false])
        #expect(turn.request.aim == range.aim)
    }

    /// #141: steering a clip-only turn to a picture mark and stopping before the next step goes out leaves the original
    /// turn's aim unchanged in every intermediate snapshot and after Stop.
    @Test func aMarkedSteerStoppedBeforeSendLeavesTheOriginalTurnsAimUnchanged() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let clipID = try #require(replay.request.aim?.clipId)
        let originalAim = AgentAim.clip(clipID)
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tool":"read_clips","args":{}}"#.utf8))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let readStep = reply("Reading the clip.", done: false, calls: [read])
        let doneStep = reply("Blurred the marked screen.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: doneStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        var snapshots: [AgentAim?] = []
        session.onChange = {
            if let first = session.project.agentThread?.turns.first { snapshots.append(first.request.aim) }
        }
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return image
        }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: originalAim)) }
        for await _ in entered { break }
        await session.steer(replay.request)
        release.yield(())
        for await _ in framing { break }
        session.stop()
        finishFrame.yield(())
        await sending.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        #expect(!snapshots.isEmpty)
        #expect(snapshots.allSatisfy { $0 == originalAim })
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(session.project.agentThread?.turns.count == 1)
        #expect(turn.request.aim == originalAim)
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [replay.request.text])
        #expect(refused.map(\.reason) == [AgentChatSession.stoppedBeforeSentReason])
    }

    /// #141: a reply that asks a question while a picture-mark steer is waiting drops the steer and leaves the original
    /// turn's aim unchanged in every intermediate snapshot and once the question opens.
    @Test func aMarkedSteerWaitingDuringAnAskingReplyLeavesTheOriginalTurnsAimUnchanged() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let clipID = try #require(replay.request.aim?.clipId)
        let originalAim = AgentAim.clip(clipID)
        let asking: JSONValue = .object([
            "say": .string("Which part should I change?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Which part should I change?"), "answers": .array([.string("The intro"), .string("The ending")])]),
        ])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: asking, model: model, stop: .complete)
            }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector)
        var snapshots: [AgentAim?] = []
        session.onChange = {
            if let first = session.project.agentThread?.turns.first { snapshots.append(first.request.aim) }
        }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: originalAim)) }
        for await _ in entered { break }
        await session.steer(replay.request)
        release.yield(())
        await sending.value
        #expect(await connector.requests.count == 1)
        #expect(!snapshots.isEmpty)
        #expect(snapshots.allSatisfy { $0 == originalAim })
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(session.project.agentThread?.turns.count == 1)
        #expect(turn.request.aim == originalAim)
        let open = try #require(session.openQuestions.first)
        #expect(session.openQuestions.count == 1)
        #expect(open.scope.clipID == clipID)
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [replay.request.text])
        #expect(refused.map(\.request.aim) == [replay.request.aim])
        #expect(refused.map(\.reason) == [AgentChatSession.askedFirstReason])
    }

    /// #141: steering to a picture mark while the final step is out and then stopping leaves the finished original turn's
    /// aim unchanged in every intermediate snapshot and after Stop.
    @Test func aMarkedSteerOnTheFinalStepLeavesTheOriginalTurnsAimUnchanged() async throws {
        struct Replay: Decodable { let request: AgentTurn.Request }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/mark.json"))
        let clipID = try #require(replay.request.aim?.clipId)
        let originalAim = AgentAim.clip(clipID)
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let doneStep = reply("Tidied the clip.")
        let laterStep = reply("Blurred the marked screen.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: doneStep, model: model, stop: .complete)
            },
            { _, model in .init(object: laterStep, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let session = try syntheticSession(connector, budget: 1)
        var snapshots: [AgentAim?] = []
        session.onChange = {
            if let first = session.project.agentThread?.turns.first(where: { $0.request.text == "Tidy this clip." }) {
                snapshots.append(first.request.aim)
            }
        }
        let (framing, frameStarted) = AsyncStream<Void>.makeStream()
        let (framed, finishFrame) = AsyncStream<Void>.makeStream()
        let image = LLMImage(label: "Marked frame", mediaType: "image/jpeg", data: Data([255, 216, 255, 217]), width: 320, height: 180)
        session.markedFrame = { _ in
            frameStarted.yield(())
            for await _ in framed { break }
            return image
        }
        let sending = Task { await session.send(.init(text: "Tidy this clip.", aim: originalAim)) }
        for await _ in entered { break }
        await session.steer(replay.request)
        release.yield(())
        for await _ in framing { break }
        session.stop()
        finishFrame.yield(())
        await sending.value
        #expect(session.status == .stopped)
        #expect(await connector.requests.count == 1)
        #expect(!snapshots.isEmpty)
        #expect(snapshots.allSatisfy { $0 == originalAim })
        let original = try #require(session.project.agentThread?.turns.first { $0.request.text == "Tidy this clip." })
        #expect(original.request.aim == originalAim)
        let refused = session.takeRefusedRequests()
        #expect(refused.map(\.request.text) == [replay.request.text])
        #expect(refused.map(\.reason) == [AgentChatSession.stoppedBeforeSentReason])
    }

    @Test func steeringChangesTheProposalGateAndSavedAim() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let steer = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "request"]))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let outside = reply("Correcting.", done: false, calls: [fixture[ai: "outside"]])
        let inside = reply("Cutting.", done: false, calls: [fixture[ai: "cut"]])
        let done = reply("Done.")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: outside, model: model, stop: .complete)
            },
            { _, model in .init(object: inside, model: model, stop: .complete) },
            { _, model in .init(object: outside, model: model, stop: .complete) },
            { _, model in .init(object: done, model: model, stop: .complete) }
        ])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        let sending = Task { await session.send(.init(text: "Edit the clip.", aim: .clip(steer.aim?.clipId))) }
        for await _ in entered { break }
        await session.steer(steer)
        release.yield(())
        await sending.value
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.request.aim == steer.aim)
        #expect(turn.steps.map(\.ok) == [false, true, false])
    }

    @Test func steeringDuringAssetPreparationRefusesThePendingProposal() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let steer = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "request"]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("Calm Piano.wav"))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let music = HarnessMusicLibrary(folder: directory) { track, projectID in
            started.yield(())
            for await _ in released { break }
            return ProjectMusic(id: track.id, clipId: nil,
                                asset: .init(file: "\(projectID)/music-calm.wav", sha256: String(repeating: "a", count: 64), durationSeconds: 15),
                                source: track.source, title: track.title, license: track.license)
        }
        let shared = try SharedResources.locate()
        let search = try await HarnessTools.call(.findMusic, arguments: .object(["mood": .string("calm piano"), "lengthSeconds": .number(10)]),
                                                 project: project, shared: shared, music: music)
        let trackID = try #require(search.fields["tracks"]?.aiArray.first?[ai: "id"].aiString)
        let pending = fixture[ai: "pendingCut"]
        guard case var .object(arguments) = pending[ai: "args"] else { throw HarnessError.invalid("Missing proposal fixture.") }
        arguments["music"] = .object(["trackId": .string(trackID)])
        let proposal = JSONValue.object(["tool": pending[ai: "tool"], "args": .object(arguments)])
        let connector = ScriptedConnector(replies: [reply("Editing.", done: false, calls: [proposal]),
                                                     reply("Correcting.", done: false, calls: [fixture[ai: "cut"]]), reply("Done.")])
        let session = try AgentChatSession(project: project, shared: shared, connector: connector, model: "fixture", music: music)
        let sending = Task {
            await session.send(.init(text: "Edit the clip.", aim: .clip(steer.aim?.clipId)))
            started.finish()
        }
        var materializer = entered.makeAsyncIterator()
        let didEnter = await materializer.next() != nil
        if didEnter { await session.steer(steer) }
        release.finish()
        await sending.value
        try #require(didEnter)
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.steps.map(\.ok) == [false, true])
        #expect(turn.steps.first?.digest.contains("Outside what the creator pointed at") == true)
        #expect(session.project.edits.cutWordIds == ["w2"] && session.project.music.isEmpty)
    }

    @Test func noteSavedWhileARevisionPreparesItsTrackSurvives() async throws {
        let vector = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/revision-note.json"))
        let replay = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/review-decisions.json"))
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay[ai: "project"]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("Calm Piano.wav"))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let preparing = PreparationCount()
        let music = HarnessMusicLibrary(folder: directory) { track, projectID in
            // The setup prepares the track at once; the revision waits until the note is saved.
            if await preparing.next() > 1 {
                started.yield(())
                for await _ in released { break }
            }
            return ProjectMusic(id: track.id, clipId: nil,
                                asset: .init(file: "\(projectID)/music-calm.wav", sha256: String(repeating: "a", count: 64), durationSeconds: 15),
                                source: track.source, title: track.title, license: track.license)
        }
        let shared = try SharedResources.locate()
        let search = try await HarnessTools.call(.findMusic, arguments: .object(["mood": .string("calm piano"), "lengthSeconds": .number(10)]),
                                                 project: project, shared: shared, music: music)
        let trackID = try #require(search.fields["tracks"]?.aiArray.first?[ai: "id"].aiString)
        func reply(_ key: String) throws -> JSONValue {
            let text = String(decoding: try JSONEncoder().encode(vector[ai: key]), as: UTF8.self).replacingOccurrences(of: "{trackId}", with: trackID)
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        }
        let session = try AgentChatSession(project: project, shared: shared,
                                           connector: ScriptedConnector(replies: [try reply("setup"), try reply("reply")]), model: "fixture", music: music)
        await session.send(.init(text: try #require(replay[ai: "request"].aiString)))
        let turn = try #require(session.project.agentThread?.turns.last)
        let change = try #require(turn.changes.last)
        try #require(!session.project.music.isEmpty)
        let message = try #require(vector[ai: "message"].aiString)
        let sending = Task {
            await session.send(.init(text: message, aim: .change(turn.id, change: change.id)))
            started.finish()
        }
        var materializer = entered.makeAsyncIterator()
        let didEnter = await materializer.next() != nil
        let fields = vector[ai: "note"]
        let note = RecordingNote(id: try #require(fields[ai: "id"].aiString), recordingKey: project.media.source.contentKey,
                                 seconds: try #require(fields[ai: "seconds"].aiDouble), text: try #require(fields[ai: "text"].aiString),
                                 spoken: false, createdAt: Date(timeIntervalSince1970: 1_764_590_400))
        if didEnter {
            var live = session.project
            live.notes.append(note)
            session.updateProject(live)
        }
        release.finish()
        await sending.value
        try #require(didEnter)
        let step = try #require(session.project.agentThread?.turns.last?.steps.last)
        #expect(step.ok, "\(step.digest)")
        #expect(session.project.notes.map(\.id) == [note.id])
        #expect(session.project.agentThread?.turns.first?.changes.last?.reviewVersion == 2)
    }

    @Test func rangeAimCanTightenSilenceWithoutSelectingNeighboringWords() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let request = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "pauseRequest"]))
        let connector = ScriptedConnector(replies: [reply("Tightening.", done: false, calls: [fixture[ai: "pause"]]), reply("Done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(request)
        let turn = try #require(session.project.agentThread?.turns.first)
        #expect(turn.steps.map(\.ok) == [true])
        #expect(session.project.edits.cutPauseIds == ["pause-after-w2"])
    }

    @Test func silenceOnlyAimRefusesAPauseThatTheActiveStoryAlreadyTightened() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let shortened = fixture[ai: "shortenedPause"]
        var project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let story = try JSONDecoder().decode(ClipRange.self, from: JSONEncoder().encode(shortened[ai: "story"]))
        project.edits.clips.append(story)
        project.edits.activeClipId = story.id
        project = try ProjectJSON.decode(ProjectJSON.encode(project))
        let request = try JSONDecoder().decode(AgentTurn.Request.self, from: JSONEncoder().encode(fixture[ai: "pauseRequest"]))
        let connector = ScriptedConnector(replies: [reply("Tightening.", done: false, calls: [fixture[ai: "pause"]]), reply("Done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(request)
        let step = try #require(session.project.agentThread?.turns.first?.steps.first)
        let refusal = try #require(shortened[ai: "refusal"].aiString)
        #expect(!step.ok && step.digest.contains(refusal) && session.project.edits == project.edits)
    }

    @Test(arguments: [true, false]) func silenceOnlyAimRefusesAShortenedPause(paced: Bool) async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/replays/aim-range.json"))
        let shortened = fixture[ai: "shortenedPause"]
        var project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let story = try JSONDecoder().decode(ClipRange.self, from: JSONEncoder().encode(shortened[ai: "story"]))
        let target = try #require(paced ? story.id : project.edits.activeClipId)
        if paced {
            project.edits.clips.append(story)
            project.edits.activeClipId = target
            project = try ProjectJSON.decode(ProjectJSON.encode(project))
        } else {
            project.edits.cutPauseIds = [try #require(shortened[ai: "id"].aiString)]
        }
        var aimFields = try #require(shortened[ai: "range"].aiObject)
        aimFields["clipId"] = .string(target)
        let aim = try JSONDecoder().decode(AgentAim.self, from: JSONEncoder().encode(JSONValue.object(aimFields)))
        let pause = fixture[ai: "pause"]
        var arguments = try #require(pause[ai: "args"].aiObject)
        arguments["clipId"] = .string(target)
        let call = JSONValue.object(["tool": pause[ai: "tool"], "args": .object(arguments)])
        let connector = ScriptedConnector(replies: [reply("Tightening.", done: false, calls: [call]), reply("Done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Tighten this silence.", aim: aim))
        let step = try #require(session.project.agentThread?.turns.first?.steps.first)
        let refusal = try #require(shortened[ai: "refusal"].aiString)
        #expect(!step.ok && step.digest.contains(refusal) && session.project.edits == project.edits)
    }

    @Test func replaysAJoinChecksItsHandlesAndUndoesIt() async throws {
        struct Replay: Decodable {
            let clipId: String
            let request: String
            let replies: [JSONValue]
            let warning: String
            let audioWarning: String
        }
        let replay = try JSONDecoder().decode(Replay.self, from: FixtureLoader.data("fixtures/agent-chat/replays/story-join.json"))
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/story-clips/story-project.voxclip"))
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: replay.replies), model: "fixture", context: .init(clipID: replay.clipId))

        await session.send(.init(text: replay.request))

        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.contains { $0.tool == "propose_timeline" && $0.ok })
        #expect(turn.steps.contains { $0.tool == "check" && $0.ok })
        #expect(turn.check?.lines.contains { $0.hasPrefix(replay.warning) } == true)
        #expect(turn.check?.lines.contains { $0.hasPrefix(replay.audioWarning) } == true)
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let part = try #require(saved.edits.clips.first?.playParts.last)
        #expect(part.transition == .dissolve)
        #expect(part.transitionSeconds == 1)
        #expect(part.audioOffsetSeconds == -0.2)
        let undone = try AgentTurns.undo(saved, plan: AgentTurns.planUndo(saved, turnId: turn.id))
        #expect(undone.edits.clips.first?.playParts.last?.transition == nil)
    }

    @Test func aSkillSentWhileWaitingStartsASavedTurn() async throws {
        struct Replay: Decodable {
            let firstMessage: String
            let waitingReply: JSONValue
            let skillName: String
            let skillMessage: String
            let skillReply: String
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/skill-while-waiting.json")
        let connector = ScriptedConnector(replies: [replay.waitingReply, reply(replay.skillReply)])
        let session = try syntheticSession(connector)
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = SkillLibrary.load(shared: try FixtureLoader.sharedRoot(), data: data)
        let skill = try #require(library.entries.first { $0.name == replay.skillName }?.resolved)

        await session.send(.init(text: replay.firstMessage))
        guard case .question = session.status else { Issue.record("Expected a question"); return }
        await session.send(.init(text: replay.skillMessage, skill: skill))
        // r16: the skill starts at once and closes the question (#114; #99 S2 retired).
        #expect(session.openQuestions.isEmpty && session.queuedRequests.isEmpty)

        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        let turns = try #require(saved.agentThread?.turns)
        #expect(turns.map(\.request.text) == [replay.firstMessage, replay.skillMessage])
        // The question ended its turn; a skill starts something else, so it carries no question (#114 round 8).
        #expect(turns.first?.state == .kept)
        #expect(turns.last?.request.skill == skill)
        let instruction = try #require(await connector.requests.last?.instruction)
        let lines = instruction.components(separatedBy: "\n")
        let messageLine = try #require(lines.firstIndex(of: "CURRENT USER MESSAGE AND CONTEXT (data)")) + 1
        #expect(try JSONDecoder().decode(AgentTurn.Request.self, from: Data(lines[messageLine].utf8)).skill == skill)
        #expect(!instruction.contains("The user added while you worked:"))
        #expect(!instruction.contains("You asked:"))
    }

    @Test func carriesSavedRecordingNotesInTheRequest() async throws {
        struct Replay: Decodable {
            let message: String
            let reply: String
            let expectedBlock: String
            let recordingPath: String
        }
        let fixture = try FixtureLoader.data("fixtures/projects/recording-notes.json")
        let replay = try JSONDecoder().decode(Replay.self, from: fixture)
        let fields = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        let take = try FixtureLoader.data("fixtures/recordings/two-recordings.voxclip")
        var wire = try #require(JSONSerialization.jsonObject(with: take) as? [String: Any])
        wire["schemaVersion"] = 9
        wire["notes"] = fields["notes"]
        var project = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: wire))
        project.media.additionalSources[0].absolutePath = replay.recordingPath
        let connector = ScriptedConnector(replies: [reply(replay.reply)])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: replay.message))
        let request = try #require(await connector.requests.first)
        #expect(request.instruction.contains(replay.expectedBlock))
    }

    @Test func boundsRecordingNotesNearestTheAim() async throws {
        struct Budget: Decodable { let noteCount: Int; let textLength: Int; let aim: Int; let maxText: Int; let maxBlock: Int }
        struct Vector: Decodable { let budget: Budget }
        let fixture = try FixtureLoader.data("fixtures/projects/recording-notes.json")
        let budget = try JSONDecoder().decode(Vector.self, from: fixture).budget
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
        let key = project.media.source.contentKey
        project.notes = (0..<budget.noteCount).map { index in
            .init(id: "note-\(index)", recordingKey: key, seconds: Double(index) / 10, text: "note-\(index) " + String(repeating: "z", count: budget.textLength), spoken: false, createdAt: project.createdAt)
        }
        let connector = ScriptedConnector(replies: [reply("Ready.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        await session.send(.init(text: "Find the hook.", context: [.init(kind: .timeRange, sourceKey: key, startSeconds: Double(budget.aim) / 10, endSeconds: 2.1)]))
        let request = try #require(await connector.requests.first)
        let section = try #require(request.instruction.range(of: "The creator's notes on the recordings:"))
        let close = try #require(request.instruction.range(of: "</recording_notes>", range: section.upperBound..<request.instruction.endIndex))
        let block = request.instruction[section.lowerBound..<close.upperBound]
        #expect(request.instruction[close.upperBound...].hasPrefix("\n\nTOOL CALLS AND RESULTS THIS TURN (data)\n"))
        let rows = try block.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
            try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }
        #expect(block.count <= budget.maxBlock)
        let text = rows.first?[ai: "text"].aiString
        #expect(text?.hasPrefix("note-\(budget.aim) ") == true)
        #expect(text?.count == budget.maxText)
        #expect(block.contains("and \(budget.noteCount - rows.count) more notes"))
    }

    @Test func carriesTheSelectedSkillInTheRequest() async throws {
        struct Replay: Decodable {
            let skillName: String
            let message: String
            let reply: String
            let dataHeading: String
            let expectedSkillStart: String
            let suggestionId: String
            let suggestionLabel: String
            let builtInAction: String
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/skill-request.json")
        let connector = ScriptedConnector(replies: [reply(replay.reply), reply(replay.reply)])
        let session = try syntheticSession(connector)
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = SkillLibrary.load(shared: try FixtureLoader.sharedRoot(), data: data)
        let skill = try #require(library.entries.first { $0.name == replay.skillName }?.resolved)
        await session.send(.init(text: replay.message, skill: skill))
        let chips = AgentSuggestions.chips(state: .init(project: session.project, lengthSeconds: 30, next: [replay.suggestionLabel]),
                                           skillBindings: [replay.suggestionId: replay.skillName])
        let chip = try #require(chips.first { $0.id == replay.suggestionId })
        #expect(chip.label == replay.suggestionLabel)
        await session.send(chip.request(using: library))
        let requests = await connector.requests
        #expect(requests.count == 2)
        for request in requests {
            // The recipe travels as data inside the message block (ADR-R57), never as prompt prose.
            let lines = request.instruction.components(separatedBy: "\n")
            let data = try #require(lines.firstIndex(of: replay.dataHeading))
            let message = try JSONDecoder().decode(JSONValue.self, from: Data(lines[data + 1].utf8))
            #expect(message[ai: "skill"][ai: "name"].aiString == replay.skillName)
            #expect(message[ai: "skill"][ai: "text"].aiString?.hasPrefix(replay.expectedSkillStart) == true)
            #expect(lines.filter { $0.contains(replay.expectedSkillStart) }.count == 1)
        }
        let saved = try ProjectJSON.decode(ProjectJSON.encode(session.project))
        #expect(saved.agentThread?.turns.map(\.request.skill) == [skill, skill])

        let emptyLibrary = SkillLibrary.load(shared: data, data: data)
        #expect(emptyLibrary.entries.isEmpty)
        let action = try #require(AgentSuggestions.WorkspaceAction(rawValue: replay.builtInAction))
        #expect(action.chip(reason: nil).enabled)
        let command = try #require(action.edit)
        let transcript = try #require(saved.transcript)
        let word = try #require(transcript.words.first { $0.kind == .word })
        var history = EditHistory(state: try EditState(transcript: transcript, edits: saved.edits))
        history.apply(.setActiveClip(clipId: nil))
        history.apply(.cutSelection(ids: [word.id]))
        #expect(history.state.cutWordIds.contains(word.id))
        history.apply(command)
        #expect(history.state.cutWordIds.isEmpty)
    }

    @Test func workerStaysActiveAfterPlanning() throws {
        let workers = AgentChatWorkers()
        let series = workers.begin(clipIDs: ["synthetic-clip"])
        let start = Date(timeIntervalSince1970: 0)
        workers.report(.planning(clip: 0, of: 1), in: series, at: start)
        workers.report(.planned(clip: 0, of: 1), in: series, at: start.addingTimeInterval(2))
        #expect(try #require(workers.snapshot.first).endedAt == nil)
        workers.finishApplying(clip: 0, succeeded: true, in: series, at: start.addingTimeInterval(5))
        workers.report(.planned(clip: 0, of: 1), in: series, at: start.addingTimeInterval(6))
        #expect(workers.snapshot.first?.state == .done)
        #expect(workers.snapshot.first?.endedAt == start.addingTimeInterval(5))
    }

    /// KK9: a queued row saved under the turn ID `q1` is a scheduler key. The next send must not reuse that key and replace
    /// the saved request. Run on sends each one once.
    @Test func aLoadedQueuedRowNamedQ1IsNotReplacedByTheNextSend() async throws {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let queued = AgentTurn(id: "q1", createdAt: Date(timeIntervalSince1970: 1), request: .init(text: "Keep the first invented line."),
                               connector: "claude-code", model: "fixture", state: .queued)
        project.agentThread = AgentThread(id: "loaded", turns: [queued])
        let connector = ScriptedConnector(replies: [reply("Done."), reply("Done.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        defer { session.close() }
        #expect(await session.send(.init(text: "Send the second invented line.")) == nil)
        #expect(session.resumeQueued() == nil)
        await session.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.contains { $0.instruction.contains("Keep the first invented line.") })
        #expect(requests.contains { $0.instruction.contains("Send the second invented line.") })
    }

    /// REGRESSIONS3: resume admission clears the write-hold flag with the other per-admission flags. A Continue that was
    /// held, then sent after Locate, stops as a plain stop and is not resumed again.
    @Test func aResumeClearsTheWriteHoldSoALaterStopIsPlain() async throws {
        let started = Gate()
        let release = Gate()
        let reading: JSONValue = .object(["say": .string("Reading the clip."), "calls": .array([]), "done": .bool(false)])
        let done: JSONValue = .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: reading, model: model, stop: .complete) },
            { _, model in
                await started.open()
                await release.wait()
                return RawCompletion(object: done, model: model, stop: .complete)
            },
        ])
        let session = try session(connector, budget: 1)
        defer { session.close(); Task { await release.open() } }
        var missing = false
        session.writeReason = { missing ? "Locate the recording to chat." : nil }
        await session.send(.init(text: "Tighten this."))
        await session.waitUntilIdle()
        guard case .budget = session.status else { Issue.record("Expected the step budget, got \(session.status)"); return }

        missing = true
        await session.resume()
        await session.waitUntilIdle()
        #expect(await connector.requests.count == 1)

        missing = false
        let resuming = Task { await session.resume() }
        await started.wait()
        session.stop()
        await release.open()
        await resuming.value
        await session.waitUntilIdle()
        let sent = await connector.requests.count
        await session.resume()
        await session.waitUntilIdle()
        #expect(await connector.requests.count == sent)
    }

    private actor Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
        func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    private func reply(_ say: String, done: Bool = true, calls: [JSONValue] = []) -> JSONValue {
        .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
    }

    private func session(_ connector: ScriptedConnector, budget: Int = 8,
                         delay: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws -> AgentChatSession {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        return try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                    model: "fixture", stepBudget: budget, delay: delay)
    }

    private func syntheticSession(_ connector: ScriptedConnector, budget: Int = 8,
                                  delay: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws -> AgentChatSession {
        let session = try session(connector, budget: budget, delay: delay)
        var project = session.project
        for index in project.transcript?.words.indices ?? 0..<0 {
            project.transcript?.words[index].text = "moon"
        }
        session.updateProject(project)
        return session
    }

    @Test func carriesTheSelectedStyleKitInTheRequest() async throws {
        struct Replay: Decodable {
            let request: AgentTurn.Request
            let tool: JSONValue
            let expectedHeading: String
            let expectedMusicTaste: String
            let expectedTargetCaption: String
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let connector = ScriptedConnector(replies: [reply("Here is the opening.", calls: [replay.tool])])
        let session = try syntheticSession(connector)
        let before = session.project
        await session.send(replay.request)
        let request = try #require(await connector.requests.first)
        #expect(request.instruction.contains(replay.expectedHeading))
        #expect(request.instruction.contains(replay.expectedMusicTaste))
        let saved = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(session.project))
        #expect(saved[ai: "styleKit"][ai: "id"] == .string("weekly-tips"))
        #expect(saved[ai: "clipStyle"][ai: "maxLengthSec"] == .number(30))
        let target = try #require(session.project.edits.clips.first { !before.edits.clips.contains($0) })
        #expect(session.project.clipStyle?.captionPicks[target.id]?.styleId == replay.expectedTargetCaption)
        #expect(session.project.captions == before.captions)
        for clip in before.edits.clips {
            #expect(session.project.captionSettings(forClip: clip.id) == before.captionSettings(forClip: clip.id))
        }
    }

    @Test func unchangedTimelineRecordsKitInOneUndoableChange() async throws {
        struct Replay: Decodable {
            let request: AgentTurn.Request
            let unchangedTool: JSONValue
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let kit = try #require(replay.request.styleKit)
        let connector = ScriptedConnector(replies: [reply("Kept the cut.", calls: [replay.unchangedTool])])
        let session = try syntheticSession(connector)
        var before = try kit.applying(to: session.project, captionStyles: [])
        before.styleKit = nil
        session.updateProject(before)
        await session.send(replay.request)
        #expect(session.project.styleKit == kit)
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.first?.ok == true)
        #expect(turn.changes.count == 1)
        #expect(session.project.clipStyle == before.clipStyle && session.project.edits == before.edits)
        let plan = try AgentTurns.planUndo(session.project, turnId: turn.id)
        #expect(try AgentTurns.undo(session.project, plan: plan).styleKit == nil)
    }

    @Test func lookCardKeepsAndUndoesOnlyTheLookWhenSpeedAlsoChanges() async throws {
        struct Replay: Decodable { let lookAndSpeedTool: JSONValue }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let connector = ScriptedConnector(replies: [reply("Softened the light and sped up the tip.", calls: [replay.lookAndSpeedTool])])
        let session = try syntheticSession(connector)
        #expect(session.project.clipControls.isEmpty)
        await session.send(.init(text: "Soften the light and speed up the tip."))
        let turn = try #require(session.project.agentThread?.turns.last)
        let card = try #require(AgentEffectCard.cards(for: turn, in: session.project).first)
        let applied = try #require(session.project.clipControls.first)
        #expect(applied.speed == 1.25 && applied.colorGrade?.preset == "softSkin")
        let removed = try AgentTurns.undoEffects([card], in: session.project)
        #expect(removed.clipControls.first?.speed == applied.speed)
        #expect(removed.clipControls.first?.colorGrade == nil)
        let kept = try AgentTurns.keepEffect(card, in: session.project)
        #expect(kept.agentThread?.turns.last?.isPending == true)
        let undo = try AgentTurns.planUndo(kept, turnId: turn.id)
        let remaining = try AgentTurns.undo(kept, plan: undo)
        #expect(remaining.clipControls.first?.speed == 1)
        #expect(remaining.clipControls.first?.colorGrade == applied.colorGrade)
    }

    @Test(arguments: [false, true]) func catalogueLookCanBeSavedFromAnEffectCard(existingLook: Bool) async throws {
        struct Replay: Decodable {
            let request: AgentTurn.Request
            let catalogueLookTool: JSONValue
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let connector = ScriptedConnector(replies: [reply("Softened the light.", calls: [replay.catalogueLookTool])])
        let session = try syntheticSession(connector)
        if existingLook, let clipID = session.project.edits.activeClipId {
            session.updateProject(try ClipControlsProject.settingLook(.warm, clipId: clipID, in: session.project))
        }
        let before = session.project.clipControls
        await session.send(.init(text: "Soften the light."))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.first?.ok == true)
        let card = try #require(AgentEffectCard.cards(for: turn, in: session.project).first)
        #expect(StyleKit.effectPart(card) == "look")
        #expect(AgentEffectCard.actionable(card, in: session.project) != nil)
        let saved = try #require(replay.request.styleKit).saving(card)
        #expect(saved.look == replay.catalogueLookTool[ai: "args"][ai: "look"][ai: "id"].aiString)
        #expect(saved.effectTemplates?["look"]?[ai: "amount"] == replay.catalogueLookTool[ai: "args"][ai: "look"][ai: "amount"])
        #expect(try StyleKit.read(saved.data()) == saved)
        #expect(try AgentTurns.undoEffects([card], in: session.project).clipControls == before)
    }

    @Test func oversizedKitFileIsRefusedOnImportAndReload() throws {
        struct Replay: Decodable { let request: AgentTurn.Request; let maxFileBytes: UInt64 }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let kit = try #require(replay.request.styleKit)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = StyleKitLibrary(data: root)
        try library.save(kit)
        let file = root.appendingPathComponent("import.voxclipkit")
        let stored = root.appendingPathComponent("kits/\(kit.id).json")
        try kit.data().write(to: file)
        #expect(try library.importing(contentsOf: file).name == kit.name)
        for path in [file, stored] {
            let handle = try FileHandle(forWritingTo: path)
            try handle.truncate(atOffset: replay.maxFileBytes + 1)
            try handle.close()
        }
        #expect(throws: StyleKitError(field: "file size")) { try library.importing(contentsOf: file) }
        #expect(throws: StyleKitError(field: "file size")) { try library.kit(id: kit.id) }
    }

    @Test func kitRejectsExplicitNullInsteadOfTreatingItAsOmitted() throws {
        let replay = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let original = try #require(replay[ai: "request"][ai: "styleKit"].aiObject)
        let fields = replay[ai: "rejectNullFields"].aiArray.compactMap(\.aiString)
        #expect(fields.count == 2)
        for field in fields {
            var kit = original
            if field == "clipStyle.tone" {
                var style = try #require(kit["clipStyle"]?.aiObject)
                style["tone"] = .null
                kit["clipStyle"] = .object(style)
            } else { kit[field] = .null }
            #expect(throws: StyleKitError(field: field)) { try StyleKit.read(JSONEncoder().encode(JSONValue.object(kit))) }
        }
    }

    @Test func untrustedKitNoteStaysInsideRequestData() async throws {
        let replay = try FixtureLoader.decode(JSONValue.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let safety = replay[ai: "untrustedKitReplay"]
        var kit = try StyleKit.read(replay[ai: "request"][ai: "styleKit"].aiEncoded())
        kit.name = try #require(safety[ai: "name"].aiString)
        kit.musicTaste = safety[ai: "musicNote"].aiString
        let length = try #require(safety[ai: "templateLength"].aiInt)
        kit.effectTemplates = ["title": .object(["text": .string(String(repeating: "z", count: length))])]
        let connector = ScriptedConnector(replies: [reply("Listed the clips.", calls: [safety[ai: "tool"]])])
        let session = try syntheticSession(connector)
        let before = session.project.edits
        await session.send(.init(text: try #require(safety[ai: "request"].aiString), styleKit: kit))
        let request = try #require(await connector.requests.first)
        let heading = try #require(safety[ai: "heading"].aiString) + "\n"
        let block = try #require(request.instruction.components(separatedBy: "\n\n").first { $0.hasPrefix(heading) })
        let message = try JSONDecoder().decode(AgentTurn.Request.self, from: Data(block.dropFirst(heading.count).utf8))
        let guidance = try #require(safety[ai: "guidance"].aiString)
        #expect(message.styleKit?.name == kit.name && message.styleKit?.musicTaste == kit.musicTaste)
        #expect(message.styleKit?.effectTemplates == nil && block.utf8.count < length)
        #expect(request.system.contains(guidance))
        #expect(!request.instruction.contains("The creator's style kit:"))
        #expect(session.project.agentThread?.turns.last?.steps.map(\.tool) == ["read_clips"])
        #expect(session.project.edits == before && session.project.styleKit == nil)
    }

    @Test func styleKitLibraryKeepsProjectSnapshotsStable() throws {
        struct Replay: Decodable {
            let request: AgentTurn.Request
            let newName: String
            let invalidIntro: String
        }
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/style-kit-request.json")
        let kit = try #require(replay.request.styleKit)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = StyleKitLibrary(data: directory)
        try library.migrate(kit.clipStyle)
        let migrated = try library.kit(id: StyleKit.migrationID)
        let initial = try #require(migrated)
        #expect(library.defaultID == initial.id && initial.name == "My style" && initial.clipStyle == kit.clipStyle)
        let imported = try library.importing(kit.data())
        let project = try syntheticSession(ScriptedConnector(replies: [])).project
        let applied = try imported.applying(to: project, captionStyles: [])
        var renamed = imported
        renamed.name = replay.newName
        let latest = try library.update(renamed)
        #expect(try library.kit(id: latest.id) == latest)
        #expect(applied.styleKit?.name == imported.name && latest.isNewer(than: applied.styleKit))
        let updated = try latest.applying(to: applied, captionStyles: [])
        #expect(updated.styleKit == latest && updated.clipStyle?.maxLengthSec == kit.clipStyle.maxLengthSec)
        var bad = imported
        bad.intro = replay.invalidIntro
        #expect(throws: StyleKitError(field: "intro")) { try library.importing(JSONEncoder().encode(bad)) }
    }

    /// The editor rebuilds cuts from sets, so a round trip can reorder them without changing what is cut.
    @Test func reorderedCutsDoNotMakeAProposalStale() async throws {
        let (entered, start) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let proposal = JSONValue.object(["tool": .string("propose_timeline"), "args": .object([
            "newClip": .object(["kind": .string("stretch"), "title": .string("Updated cut")]),
            "parts": .array([.object(["startWord": .number(14), "endWord": .number(15)])]),
            "reason": .string("Use the opening.")
        ])])
        let response = reply("Here is the cut.", calls: [proposal])
        let connector = ScriptedConnector(script: [{ _, model in
            start.yield(())
            for await _ in released { break }
            return .init(object: response, model: model, stop: .complete)
        }])
        let session = try session(connector)
        var base = session.project
        let words = try #require(base.transcript?.words)
        base.edits.cutWordIds = [words[0].id, words[1].id]
        session.updateProject(base)
        let sending = Task { await session.send(.init(text: "Make a cut")) }
        for await _ in entered { break }
        var reordered = session.project
        reordered.edits.cutWordIds.reverse()
        session.updateProject(reordered)
        release.yield(())
        await sending.value

        let step = try #require(session.project.agentThread?.turns.last?.steps.first)
        #expect(step.ok, "\(step.digest)")
    }

    enum InFlightChange: CaseIterable { case bookkeeping, word, cut, clip }

    @Test(arguments: InFlightChange.allCases)
    func guardsProposalInputsWhileTheConnectorIsRunning(_ change: InFlightChange) async throws {
        let (entered, start) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let proposal = JSONValue.object(["tool": .string("propose_timeline"), "args": .object([
            "newClip": .object(["kind": .string("stretch"), "title": .string("Updated cut")]),
            "parts": .array([.object(["startWord": .number(14), "endWord": .number(15)])]),
            "reason": .string("Use the opening.")
        ])])
        let response = reply("Here is the cut.", calls: [proposal])
        let connector = ScriptedConnector(script: [{ _, model in
            start.yield(())
            for await _ in released { break }
            return .init(object: response, model: model, stop: .complete)
        }])
        let session = try session(connector)
        let sending = Task { await session.send(.init(text: "Make a cut")) }
        for await _ in entered { break }
        var updated = session.project
        switch change {
        case .bookkeeping:
            updated.modifiedAt = updated.modifiedAt.addingTimeInterval(60)
            updated.agentThread = .init(id: "updated-thread")
        case .word: updated.transcript?.words[0].text = "changed"
        case .cut: updated.edits.cutWordIds.append(updated.transcript!.words[0].id)
        case .clip: updated.edits.clips[0].title = "Renamed clip"
        }
        session.updateProject(updated)
        release.yield(())
        await sending.value

        let turn = try #require(session.project.agentThread?.turns.last)
        let step = try #require(turn.steps.first)
        if change == .bookkeeping {
            #expect(step.ok, "\(step.digest)")
            #expect(turn.state == .pending)
        } else {
            #expect(!step.ok)
            #expect(step.digest.contains("stale: the words changed"))
        }
    }

    @Test(arguments: [nil, 3, 8] as [Int?])
    func guardsLaterProposalAfterReadingFrames(editedWord: Int?) async throws {
        func proposal(_ title: String, start: Double, end: Double) -> JSONValue {
            .object(["tool": .string("propose_timeline"), "args": .object([
                "newClip": .object(["kind": .string("stretch"), "title": .string(title)]),
                "parts": .array([.object(["startWord": .number(start), "endWord": .number(end)])]),
                "reason": .string("Use this part.")
            ])])
        }
        let frames: JSONValue = .object(["tool": .string("read_frames"), "args": .object(["times": .array([.number(0.2)])])])
        let connector = ScriptedConnector(replies: [reply("Here are the cuts.", calls: [
            proposal("First cut", start: 0, end: 2), frames, proposal("Second cut", start: 3, end: 7)
        ])])
        let shared = try SharedResources.locate()
        let source = shared.root.appendingPathComponent("fixtures/media/counter-1080p.mp4")
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/story-clips/story-project.voxclip"))
        project.media.source.absolutePath = source.path
        project.media.source.sizeBytes = Int64(try #require(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        project.media.source.contentKey = try JSONProjectStore.contentKey(for: source)
        let (entered, start) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let session = try AgentChatSession(project: project, shared: shared, connector: connector, model: "fixture",
            decodeFrames: { _, _ in
                start.yield(())
                for await _ in released { break }
                return []
            })
        let sending = Task {
            defer { start.finish() }
            await session.send(.init(text: "Make two cuts"))
        }
        for await _ in entered {
            if let editedWord {
                var updated = session.project
                updated.transcript?.words[editedWord].text = "edited outside chat"
                session.updateProject(updated)
            }
            release.yield(())
            break
        }
        await sending.value

        let steps = try #require(session.project.agentThread?.turns.last?.steps)
        try #require(steps.count == 3)
        #expect(steps[0].ok, "\(steps[0].digest)")
        #expect(steps[1].ok, "\(steps[1].digest)")
        #expect(session.project.edits.clips.contains { $0.title == "First cut" })
        #expect(steps[2].ok == (editedWord == nil), "\(steps[2].digest)")
        #expect(session.project.edits.clips.contains { $0.title == "Second cut" } == (editedWord == nil))
        if let editedWord {
            #expect(steps[2].digest.contains("stale: the words changed"))
            #expect(session.project.transcript?.words[editedWord].text == "edited outside chat")
        }
    }

    @Test func appliesBothProposalsWhenTheFirstSaveNormalizesEdits() async throws {
        func proposal(_ title: String, start: Double, end: Double) -> JSONValue {
            .object(["tool": .string("propose_timeline"), "args": .object([
                "newClip": .object(["kind": .string("stretch"), "title": .string(title)]),
                "parts": .array([.object(["startWord": .number(start), "endWord": .number(end)])]),
                "reason": .string("Use this part.")
            ])])
        }
        let connector = ScriptedConnector(replies: [reply("Here are two clips.", calls: [
            proposal("First clip", start: 0, end: 2), proposal("Second clip", start: 3, end: 7)
        ])])
        let session = try session(connector)
        let word = try #require(session.project.transcript?.words.last)
        var normalized = false
        session.saveProposal = { candidate in
            guard !normalized else { return candidate }
            var saved = candidate
            saved.edits.corrections[word.id] = "Normalized"
            normalized = true
            return saved
        }

        await session.send(.init(text: "Make two clips"))

        #expect(session.project.edits.corrections[word.id] == "Normalized")
        #expect(session.project.edits.clips.contains(where: { $0.title == "Second clip" }))
    }

    @Test func revisesFivePartOpeningOnTheSamePendingClip() async throws {
        func parts(_ starts: [Int]) -> JSONValue {
            .array(starts.map { .object(["startWord": .number(Double($0)), "endWord": .number(Double($0))]) })
        }
        func proposal(_ args: [String: JSONValue]) -> JSONValue {
            .object(["tool": .string("propose_timeline"), "args": .object(args)])
        }
        let connector = ScriptedConnector(replies: [reply("Here is the cut.", calls: [proposal([
            "newClip": .object(["kind": .string("story"), "title": .string("Five parts")]),
            "parts": parts([14, 9, 11, 13, 16]), "reason": .string("Start on the result.")
        ])])])
        let session = try session(connector)
        let originalClips = session.project.edits.clips
        await session.send(.init(text: "Make one X clip from the best parts"))
        let original = try #require(session.project.agentThread?.turns.last)
        let clip = try #require(session.project.edits.clips.first { !originalClips.contains($0) })
        let correctedParts = parts([15, 9, 11, 13, 16])
        await connector.append(reply("Changed the opening.", calls: [proposal([
            "clipId": .string(clip.id), "revises": .string(original.id), "parts": correctedParts,
            "reason": .string("Use the other opening.")
        ])]))
        await session.send(.init(text: "Use the other opening instead"))
        let thread = try #require(session.project.agentThread)
        try #require(thread.turns.last?.steps.first?.ok == true)
        #expect(thread.turns.filter(\.isPending).map(\.id) == [original.id])
        let revised = try #require(session.project.edits.clips.first { $0.id == clip.id })
        #expect(revised.parts?.count == 5)
        #expect(revised.parts?.dropFirst().map(\.startWordId) == clip.parts?.dropFirst().map(\.startWordId))
        #expect(revised.parts?.first?.startWordId != clip.parts?.first?.startWordId)
        let undo = try AgentTurns.planUndo(session.project, turnId: original.id)
        #expect(try AgentTurns.undo(session.project, plan: undo).edits.clips == originalClips)
    }

    @Test func timelineRewriteQuotesTheReplacementAndWordIDs() async throws {
        let call: JSONValue = .object(["tool": .string("propose_timeline"), "args": .object([
            "clipId": .string("clip-2f1c"), "reason": .string("Tighten the opening."),
            "rewrites": .array([.object(["startWord": .number(9), "endWord": .number(10),
                                       "text": .string("Start here"), "reason": .string("Tighten the opening.")])])
        ])])
        let session = try session(ScriptedConnector(replies: [reply("Ready.", calls: [call])]))
        let before = session.project
        await session.send(.init(text: "Rewrite the opening"))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.first?.ok == true)
        let offer = try #require(turn.offers.first)
        #expect(offer.kind == .revoice)
        #expect(offer.brief == "Start here")
        #expect(offer.words == ProjectClock.build(before).words[9...10].map(\.id))
        #expect((session.project.voiceLab.assets ?? []) == (before.voiceLab.assets ?? []))
        #expect(session.project.voiceLab.segments == before.voiceLab.segments)
    }

    @Test(arguments: [false, true]) func finalCheckReflectsTheFinalClipAndRequestedTargets(editAfterCheck: Bool) async throws {
        let clipID = "clip-2f1c"
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let first = try #require(project.edits.clips.first { $0.id == clipID })
        let check: JSONValue = .object(["tool": .string("check"), "args": .object([
            "clipId": .string(clipID), "targets": .array(editAfterCheck ? [.string("X")] : [])
        ])])
        let edit: JSONValue = .object(["tool": .string("propose_timeline"), "args": .object([
            "clipId": .string(clipID), "title": .string("Final title"), "reason": .string("Name the cut.")
        ])])
        let connector = ScriptedConnector(replies: [reply("Ready.", calls: editAfterCheck ? [check, edit] : [check])])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
            model: "fixture", check: { project, clipID, targets in
                let title = project.edits.clips.first { $0.id == clipID }?.title ?? "Missing"
                return .object(["ok": .bool(true), "lines": .array([.string("\(title): \(targets.joined(separator: ","))")])])
            })
        await session.send(.init(text: "Check the cut for X"))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.count == (editAfterCheck ? 2 : 1))
        #expect(turn.steps.map(\.ok) == (editAfterCheck ? [true, true] : [true]))
        let expected = editAfterCheck ? "Final title" : first.title ?? "Missing"
        #expect(turn.check?.lines == ["\(expected): X"])
    }

    /// #114 V10: a turn that ends with a question is finalized like a finished one. A check made before an edit on the same
    /// clip is run again, so its card shows the final clip.
    @Test func aQuestionRefreshesAStaleCheckBeforeItEndsTheTurn() async throws {
        let clipID = "clip-2f1c"
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let check: JSONValue = .object(["tool": .string("check"), "args": .object(["clipId": .string(clipID), "targets": .array([.string("X")])])])
        let edit: JSONValue = .object(["tool": .string("propose_timeline"), "args": .object([
            "clipId": .string(clipID), "title": .string("Final title"), "reason": .string("Name the cut.")
        ])])
        let asking: JSONValue = .object(["say": .string("Ready."), "calls": .array([check, edit]), "done": .bool(false),
                                         "question": .object(["text": .string("Keep it?"), "answers": .array([.string("Yes"), .string("No")])])])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: ScriptedConnector(replies: [asking]),
            model: "fixture", check: { project, clipID, targets in
                let title = project.edits.clips.first { $0.id == clipID }?.title ?? "Missing"
                return .object(["ok": .bool(true), "lines": .array([.string("\(title): \(targets.joined(separator: ","))")])])
            })
        await session.send(.init(text: "Check the cut for X"))
        guard case .question = session.status else { Issue.record("Expected a question, got \(session.status)"); return }
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.map(\.ok) == [true, true])
        #expect(turn.check?.lines == ["Final title: X"])
        #expect(turn.summary.contains("Keep it?"))
    }

    @Test(arguments: [false, true]) func finalCheckDoesNotCompleteStoppedTurn(cancelTask: Bool) async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(replies: [reply("Ready.")])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
            model: "fixture", check: { _, _, _ in
                started.yield(())
                for await _ in released { break }
                return .object(["ok": .bool(true), "lines": .array([.string("Late check result")])])
            })

        let sending = Task { await session.send(.init(text: "Check the cut")) }
        for await _ in entered { break }
        if cancelTask { sending.cancel() } else { session.stop() }
        release.yield(())
        await sending.value

        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(session.status == .stopped)
        #expect(turn.state == .stopped)
        #expect(turn.check == nil)
    }

    @Test(arguments: [false, true]) func finalCheckPreservesExplicitClipAndShape(editAfterCheck: Bool) async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let checkedClip = try #require(project.edits.clips.first { $0.id == "clip-9a0b" })
        let targets = editAfterCheck ? ["9:16"] : ["9:16", "X"]
        let check: JSONValue = .object(["tool": .string("check"), "args": .object([
            "clipId": .string(checkedClip.id), "targets": .array(targets.map(JSONValue.string))
        ])])
        let edit: JSONValue = .object(["tool": .string("propose_timeline"), "args": .object([
            "clipId": .string(checkedClip.id), "title": .string("Final title"), "reason": .string("Name the cut.")
        ])])
        let connector = ScriptedConnector(replies: [reply("Ready.", calls: editAfterCheck ? [check, edit] : [check])])
        let checkCount = Mutex(0)
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
            model: "fixture", context: .init(clipID: "clip-2f1c"), check: { project, clipID, targets in
                checkCount.withLock { $0 += 1 }
                let title = project.edits.clips.first { $0.id == clipID }?.title ?? "Missing"
                return .object(["ok": .bool(true), "lines": .array([.string("\(title): \(targets.joined(separator: ","))")])])
            })
        await session.send(.init(text: "Check the cut for X"))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.map(\.ok) == (editAfterCheck ? [true, true] : [true]))
        let title = editAfterCheck ? "Final title" : checkedClip.title ?? "Missing"
        #expect(turn.check?.lines == ["\(title): 9:16,X"])
        #expect(checkCount.withLock { $0 } == (editAfterCheck ? 2 : 1))
    }

    @Test func finalCheckSkipsAClipRemovedAfterItsCheck() async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let open = try #require(project.edits.clips.first { $0.id == "clip-2f1c" })
        var removed = project
        removed.edits.clips.removeAll { $0.id == "clip-9a0b" }
        let check: JSONValue = .object(["tool": .string("check"), "args": .object([
            "clipId": .string("clip-9a0b"), "targets": .array([.string("9:16")])
        ])])
        final class Box: @unchecked Sendable { weak var session: AgentChatSession? }
        let box = Box()
        let checked = Mutex<[String]>([])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: [reply("Ready.", calls: [check])]),
            model: "fixture", context: .init(clipID: open.id), check: { [removed] project, clipID, targets in
                checked.withLock { $0.append(clipID) }
                // The checked clip goes away before the turn ends, as when a later step replaces it.
                if clipID == "clip-9a0b" {
                    await MainActor.run { box.session?.updateProject(removed) }
                }
                let title = project.edits.clips.first { $0.id == clipID }?.title ?? "Missing"
                return .object(["ok": .bool(true), "lines": .array([.string("\(title): \(targets.joined(separator: ","))")])])
            })
        box.session = session
        await session.send(.init(text: "Check it"))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(checked.withLock { $0 } == ["clip-9a0b", open.id])
        #expect(turn.check?.lines == ["\(open.title ?? "Missing"): 9:16"])
    }

    @Test(arguments: [false, true]) func checksBeforeDone(explicit: Bool) async throws {
        let vectors = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/check-cases.json"))
        let empty = try #require(vectors[ai: "cases"].aiArray.first { $0[ai: "id"].aiString == "empty" })
        let project = try ProjectJSON.decode(JSONEncoder().encode(empty[ai: "project"]))
        let clip = try #require(project.edits.clips.first)
        let check: JSONValue = .object(["tool": .string("check"), "args": .object([
            "clipId": .string(clip.id), "targets": .array([])
        ])])
        let connector = ScriptedConnector(replies: [reply("Ready.", calls: explicit ? [check] : [])])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "fixture")
        await session.send(.init(text: "Check this clip"))
        let actual = session.project.agentThread?.turns.last?.check
        #expect(actual == AgentTurn.Check(ok: false, lines: ["The clip has nothing to play."]))
        if explicit {
            #expect(session.project.agentThread?.turns.last?.steps.contains { $0.tool == "check" && $0.ok } == true)
        }
    }

    @Test func wrappedProposalKeepsItsClipTarget() async throws {
        let timeline: JSONValue = .object([
            "clipId": .string("clip-2f1c"), "title": .string("Paper moon"), "reason": .string("Name the cut.")
        ])
        let call: JSONValue = .object(["tool": .string("propose_timeline"), "args": .object(["timelines": .array([timeline])])])
        let connector = ScriptedConnector(replies: [reply("Proposed a title.", calls: [call])])
        let session = try syntheticSession(connector)

        await session.send(.init(text: "Name the cut"))

        #expect(session.activity.finishedSteps.first?.step.targetClipID == "clip-2f1c")
    }

    @Test(arguments: [false, true]) func freshPreflightDoesNotReusePreviousTurn(stopping: Bool) async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let probes = Mutex(0)
        let call: JSONValue = .object(["tool": .string("read_transcript"), "args": .object([:])])
        let response = reply("Read the cut.", calls: [call])
        let connector = ScriptedConnector(script: [{ _, model in .init(object: response, model: model, stop: .complete) }], availability: {
            let first = probes.withLock { count in count += 1; return count == 1 }
            guard !first else { return .ready }
            started.yield(())
            for await _ in released { break }
            return stopping ? .ready : .unavailable(reason: "Offline")
        })
        let session = try syntheticSession(connector)
        await session.send(.init(text: "Read the cut"))
        let previous = session.activity
        #expect(previous.turnID != nil && previous.startedAt != nil && previous.endedAt != nil)
        #expect(previous.finishedSteps.count == 1)

        let sending = Task { await session.send(.init(text: "Check the cut")) }
        for await _ in entered { break }
        if stopping { session.stop() }
        release.finish()
        await sending.value

        let expected: AgentChatSession.Status = stopping ? .stopped : .unavailable(.unavailable(reason: "Offline"))
        #expect(session.activity.state == expected)
        #expect(session.activity.turnID == nil && session.activity.startedAt == nil && session.activity.endedAt == nil)
        #expect(session.activity.activeStep == nil && session.activity.finishedSteps.isEmpty)
        #expect(session.project.agentThread?.turns.filter { $0.state != .queued }.count == 1)
        // Stop holds a request it caught during its check behind Run on (#112); a failed check hands it back.
        #expect(session.queuedRequests.map(\.request.text) == (stopping ? ["Check the cut"] : []))
    }

    @Test func deliversRefusalsAndStopsAtTheStepBudget() async throws {
        let call: JSONValue = .object(["tool": .string("export"), "args": .object([:])])
        let step = reply("Working", done: false, calls: [call])
        let connector = ScriptedConnector(replies: [step, step, reply("No export was made.")])
        let session = try session(connector, budget: 2)
        var toolSteps: [Int] = []
        session.onChange = {
            if let step = session.activity.activeStep, step.ordinal > 0, toolSteps.last != step.ordinal {
                toolSteps.append(step.ordinal)
            }
        }

        await session.send(.init(text: "Export this"))

        let requests = await connector.requests
        #expect(toolSteps == [1, 2])
        #expect(session.activity.state == .budget(2))
        #expect(session.activity.startedAt != nil)
        #expect(session.activity.activeStep == nil)
        #expect(session.activity.thoughtSummary.isEmpty)
        #expect(session.activity.finishedSteps.map(\.step.labelKey) == ["export", "export"])
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("Unknown tool: export") == true)
        #expect(session.status == .budget(2))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.state == .stopped)
        #expect(turn.steps.map(\.ok) == [false, false])
        #expect(turn.changes.isEmpty)

        await session.resume()
        #expect(session.status == .finished)
        #expect(session.project.agentThread?.turns.map(\.id) == [turn.id])
    }

    @Test func steersTheNextRequestAndQueuesTheNextTurn() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let first = reply("Working", done: false)
        let done = reply("Ready")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: first, model: model, stop: .complete)
            },
            { _, model in .init(object: done, model: model, stop: .complete) },
            { _, model in .init(object: done, model: model, stop: .complete) }
        ])
        let session = try session(connector)
        let sending = Task { await session.send(.init(text: "Start")) }
        for await _ in entered { break }
        await session.send(.init(text: "Queued separately"))
        await session.steer(.init(text: "Change direction"))
        release.yield(())
        await sending.value

        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests[1].instruction.contains("The user added while you worked:\n"))
        #expect(requests[1].instruction.contains("Change direction"))
        #expect(!requests[1].instruction.contains("Queued separately"))
        #expect(session.project.agentThread?.turns.map(\.request.text) == ["Start", "Queued separately"])
    }

    @Test(arguments: [true, false]) func runsUndeliveredSteersBeforeQueuedTurns(done: Bool) async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let last = reply("Last reply", done: done)
        let complete = reply("Done")
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: last, model: model, stop: .complete)
            },
            { _, model in .init(object: complete, model: model, stop: .complete) },
            { _, model in .init(object: complete, model: model, stop: .complete) },
            { _, model in .init(object: complete, model: model, stop: .complete) }
        ])
        let session = try session(connector, budget: 1)
        let sending = Task { await session.send(.init(text: "Start")) }
        for await _ in entered { break }
        await session.steer(.init(text: "Change direction"))
        await session.steer(.init(text: "Change tone"))
        await session.send(.init(text: "Queued separately"))
        release.yield(())
        await sending.value

        #expect(await connector.requests.count == 4)
        #expect(session.project.agentThread?.turns.map(\.request.text) == ["Start", "Change direction", "Change tone", "Queued separately"])
    }

    @Test func discardsTheInFlightReplyOnStop() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let forbidden: JSONValue = .object(["tool": .string("export"), "args": .object([:])])
        let late = reply("Never display this", calls: [forbidden])
        let connector = ScriptedConnector(script: [{ _, model in
            started.yield(())
            for await _ in released { break }
            return .init(object: late, model: model, stop: .complete)
        }])
        let session = try session(connector)
        let sending = Task { await session.send(.init(text: "Start")) }
        for await _ in entered { break }
        session.stop()
        release.yield(())
        await sending.value

        #expect(session.status == .stopped)
        #expect(session.project.agentThread?.turns.last?.steps.isEmpty == true)
        #expect(session.project.agentThread?.turns.last?.summary.isEmpty == true)
    }

    @Test func correctsAnInvalidReplyThenChecksAnUnsupportedClaimOnce() async throws {
        let claim = reply("Added music.")
        let connector = ScriptedConnector(replies: [.null, claim, claim])
        let session = try session(connector, budget: 1)

        await session.send(.init(text: "Find a soundtrack"))

        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests[1].instruction.contains("did not match agent_step"))
        #expect(requests[2].instruction.contains("no music change was made"))
        #expect(session.project.agentThread?.turns.last?.check?.lines == ["Claude said it added music, but nothing changed there."])
    }
}

/// How many times a test's music library has prepared a track.
private actor PreparationCount {
    private var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

/// Holds the connector's `held`-th status check until `released` yields.
private actor HeldCheck {
    private let held: Int
    private let entered: AsyncStream<Void>.Continuation
    private let released: AsyncStream<Void>
    private var calls = 0

    init(_ held: Int, entered: AsyncStream<Void>.Continuation, released: AsyncStream<Void>) {
        self.held = held
        self.entered = entered
        self.released = released
    }

    func status() async -> ConnectorStatus {
        calls += 1
        if calls == held {
            entered.yield(())
            for await _ in released { break }
        }
        return .ready
    }
}

/// What the session quoted back since the last look, as #114's notice for one batch (#112 quote, r16 reconcile).
@MainActor private func quoted(_ session: AgentChatSession) -> [String] {
    let refused = session.takeRefusedRequests()
    return refused.isEmpty ? [] : [AgentChatSession.notSentNotice(refused.map(\.request.text))]
}
