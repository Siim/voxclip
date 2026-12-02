import Foundation
import Testing
@testable import VoxClipCore
import VoxClipTestSupport
@testable import VoxClip

@MainActor struct AgentChatViewTests {
    private func open(_ connector: ScriptedConnector? = nil, withThreeTakes: Bool = false) throws -> EditorModel {
        let app = AppModel(settingsStore: RegressionSettingsStore())
        if let connector { app.connectorOverride = { _ in connector } }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let project: Project
        if withThreeTakes {
            let vectors = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtures.appendingPathComponent("agent-chat/suggestion-cases.json")))
            project = try ProjectJSON.decode(JSONEncoder().encode(vectors[ai: "projects"][ai: "three"]))
        } else {
            project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/clip-from-long-take.voxclip")))
        }
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        if connector != nil { app.set("llm.connector", .string("claude-code")) }
        return editor
    }

    private func call(_ name: String, _ args: [String: JSONValue]) -> JSONValue {
        .object(["tool": .string(name), "args": .object(args)])
    }

    private func proposal(_ title: String, word: Int) -> JSONValue {
        call("propose_timeline", [
            "newClip": .object(["kind": .string("story"), "title": .string(title)]),
            "parts": .array([word + 1, word].map { .object(["startWord": .number(Double($0)), "endWord": .number(Double($0))]) }),
            "reason": .string("Keep the result.")
        ])
    }

    private func reply(_ calls: [JSONValue], done: Bool = true) -> JSONValue {
        .object(["say": .string("Here is the cut."), "calls": .array(calls), "done": .bool(done)])
    }

    @Test func openingChatWithoutAnAgentLeavesTheProjectUnchanged() throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        let before = editor.project
        let chat = editor.agentChat
        #expect(chat.turns.isEmpty)
        #expect(chat.chips.count == 4)
        #expect(chat.disabledReason == "Choose an AI in Settings › AI to chat. Start from a recording, the panels and Export work without one.")
        #expect(editor.project == before)
        #expect(!editor.document.isDocumentEdited)
    }

    @Test func aChipMakesARealTurnThatCanBeKeptAndUndone() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14), proposal("Follow-up", word: 9)])]))
        defer { editor.close() }
        let before = editor.project.edits.clips
        let chat = editor.agentChat
        await chat.send(try #require(chat.chips.first(where: \.enabled)).prompt)
        let turn = try #require(chat.turns.last)
        let failures = turn.steps.filter { !$0.ok }.map(\.digest)
        #expect(failures.isEmpty, "\(failures)")
        #expect(turn.changes.count == 2)
        #expect(turn.state == .pending)
        #expect(editor.project.edits.clips.count == before.count + 2)
        chat.keep(turn.id)
        #expect(chat.turns.last?.state == .kept)
        #expect(editor.project.edits.clips.count == before.count + 2)
        chat.undo(turn.id)
        #expect(chat.turns.last?.state == .undone)
        #expect(editor.project.edits.clips == before)
    }

    @Test func undoingOneChangeLeavesTheOtherApplied() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14), proposal("Follow-up", word: 9)])]))
        defer { editor.close() }
        let before = editor.project.edits.clips.count
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        let change = try #require(turn.changes.last)
        chat.undo(turn.id, change: change.id)
        #expect(chat.turns.last?.changes.map(\.state) == [.applied, .undone])
        #expect(editor.project.edits.clips.count == before + 1)
        chat.redo(turn.id, change: change.id)
        #expect(editor.project.edits.clips.count == before + 2)
    }

    @Test func stopLeavesAnAppliedProposalPending() async throws {
        let (entered, observe) = AsyncStream<Void>.makeStream()
        let (release, allow) = AsyncStream<Void>.makeStream()
        let first = reply([proposal("Result", word: 14)], done: false)
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: first, model: model, stop: .complete) },
            { _, model in
                observe.yield(); observe.finish()
                for await _ in release { break }
                return RawCompletion(object: .object(["say": .string("Done."), "done": .bool(true)]), model: model, stop: .complete)
            }
        ])
        let editor = try open(connector)
        defer { editor.close(); allow.finish() }
        let chat = editor.agentChat
        let run = Task { defer { observe.finish() }; await chat.send("Make a clip") }
        for await _ in entered { break }
        #expect(chat.isRunning)
        chat.stop()
        allow.yield(); allow.finish()
        await run.value
        #expect(!chat.isRunning)
        #expect(chat.turns.last?.changes.count == 1)
        #expect(chat.turns.last?.isPending == true)
    }

    @Test func paidOfferDoesNotReachTheApprovalPathUntilClicked() async throws {
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("generateMusic"), "target": .string("clip-2f1c"), "brief": .string("Quiet piano")])])])
        let editor = try open(connector)
        defer { editor.close() }
        var approvals: [String] = []
        editor.app.agentChatOfferOverride = { offer in approvals.append(offer.id) }
        await editor.agentChat.send("Offer music")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        #expect(approvals.isEmpty)
        #expect(editor.project.music.isEmpty)
        editor.agentChat.openOffer(offer)
        #expect(approvals == [offer.id])
        #expect(editor.project.music.isEmpty)
    }

    @Test func composerQueuesReturnAndSteersCommandReturn() async throws {
        let (entered, observe) = AsyncStream<Void>.makeStream()
        let (release, allow) = AsyncStream<Void>.makeStream()
        let active = reply([], done: false), ready = reply([])
        let connector = ScriptedConnector(script: [
            { _, model in
                observe.yield(); observe.finish()
                for await _ in release { break }
                return .init(object: active, model: model, stop: .complete)
            },
            { _, model in .init(object: ready, model: model, stop: .complete) },
            { _, model in .init(object: ready, model: model, stop: .complete) }
        ])
        let editor = try open(connector)
        defer { editor.close(); allow.finish() }
        let chat = editor.agentChat
        chat.draft = "Start"
        let run = Task { defer { observe.finish() }; await chat.submitDraft() }
        for await _ in entered { break }
        #expect(chat.placeholder == "Queue a follow-up…")
        chat.draft = "Queued separately"
        await chat.submitDraft()
        chat.draft = "Change direction"
        await chat.submitDraft(steer: true)
        allow.yield(); allow.finish()
        await run.value
        let requests = await connector.requests
        #expect(requests.count == 3)
        #expect(requests.dropFirst().first?.instruction.contains("Change direction") == true)
        #expect(chat.turns.map(\.request.text) == ["Start", "Queued separately"])
        #expect(chat.draft.isEmpty)
    }
}
