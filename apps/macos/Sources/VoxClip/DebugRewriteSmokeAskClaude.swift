#if DEBUG
import AppKit
import Foundation
import SwiftUI
import VoxClipCore
import VoxClipMedia

// ✦ Ask Claude in the Rewrite smoke (design.md §6.8, agent-chat-proposals.md): the user selects words, focuses Agent
// Chat with them attached, sends a message, and reviews, adjusts, undoes and redoes effect cards inline. A scripted
// Claude Code connector answers; nothing is paid or sent anywhere.

/// Claude Code on a plan, answering every scripted chat request with `reply`.
actor AskClaudeSmokeConnector: LLMConnector {
    nonisolated let id: ConnectorID = .claudeCode
    let reply: String
    private(set) var requests: [LLMRequest] = []
    init(reply: String) { self.reply = reply }
    func status() -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { "claude.ai" }
    func models(refresh: Bool) -> [LLMModel] { [LLMModel(id: "smoke-claude", name: "Smoke Claude", contextTokens: 128_000, source: .curated)] }
    func contextTokens(model: String) -> Int? { 128_000 }
    func send(_ request: LLMRequest, model: String) -> RawCompletion {
        requests.append(request)
        let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(reply.utf8))
        return RawCompletion(text: reply, object: parsed, model: model, stop: .complete)
    }
}

extension DebugRewriteSmoke {
    nonisolated static func chatReply(_ say: String, calls: [[String: Any]]) -> String {
        (try? JSONSerialization.data(withJSONObject: ["say": say, "calls": calls, "done": true])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    nonisolated static func timelineCall(clipID: String = "clip-whole", reason: String, effects: [[String: Any]]) -> [String: Any] {
        ["tool": "propose_timeline", "args": ["clipId": clipID, "reason": reason, "effects": effects]]
    }

    /// No takes are made, so the exact-length pass would only repeat these: their fixture counts as exact already.
    static var askFixture: Fixture { Fixture(rewrites: [.passage(baseScript)], voice: RewriteSmokeVoiceScript(exactFit: true), wholeClip: true) }

    static var askClaudeScenarios: [Definition] { [
        Definition(id: "S-ask-bleep-blur", title: "Chat effects: blur and bundled sound, Adjust, undo one, Undo all and Redo",
                   requiresCompletion: false, fixture: askFixture) { harness in
            let reply = chatReply("Blurred the invoice and added a pop sound.", calls: [
                timelineCall(reason: "Blur the invoice and accent the beat.", effects: [
                    ["kind": "blur", "startWord": 6, "endWord": 9, "reason": "Blur the invoice",
                     "rect": ["x": 0.55, "y": 0.2, "width": 0.35, "height": 0.3]],
                    ["kind": "soundEffect", "startWord": 7, "endWord": 8, "reason": "Accent the amount", "query": "pop"],
                ])
            ])
            try await AskClaudeSmoke(harness, reply: reply).run(
                words: 6...10,
                instruction: "blur the invoice on screen and add a pop",
                expected: [.blur, .sound],
                undoOne: .blur,
                adjust: .blur)
        },
        Definition(id: "S-ask-overlay", title: "Chat effects: a title, an emoji and a zoom; the paid rewrite waits for its offer click; Adjust; Undo all",
                   requiresCompletion: false, fixture: askFixture) { harness in
            let wordIDs = harness.editor.map { Array($0.words[13...18].map(\.id)) } ?? (13...18).map { "w\($0)" }
            let reply = chatReply("Added a title, an emoji and a zoom, and offered a rewrite.", calls: [
                timelineCall(reason: "Highlight the passage.", effects: [
                    ["kind": "motionTitle", "startWord": 11, "endWord": 13, "reason": "Add title", "text": "Day 1"],
                    ["kind": "emojiPop", "startWord": 15, "endWord": 17, "reason": "Add emoji", "text": "\u{2B50}"],
                    ["kind": "zoom", "startWord": 11, "endWord": 14, "reason": "Push in", "scale": 1.2],
                ]),
                ["tool": "offer", "args": [
                    "kind": "revoice", "target": "clip-whole", "words": wordIDs, "brief": "film a quick clip in one go"
                ]]
            ])
            try await AskClaudeSmoke(harness, reply: reply).run(
                words: 11...18,
                instruction: "add a title Day 1, an emoji and a zoom",
                expected: [.title, .sticker],
                expectedZooms: 1,
                undoOne: .sticker,
                offers: 1,
                adjust: .title)
        },
    ] }
}

/// The consent prompts a scenario answered.
@MainActor final class ConsentLog { var actions: [ConnectorConsentAction] = [] }

/// Drives one chat effects scenario on the harness's editor and records a step, with its checks, after each user action.
@MainActor struct AskClaudeSmoke {
    let harness: DebugRewriteSmoke.Harness
    let fake: AskClaudeSmokeConnector
    init(_ harness: DebugRewriteSmoke.Harness, reply: String) { self.harness = harness; fake = AskClaudeSmokeConnector(reply: reply) }

    typealias Check = DebugRewriteSmoke.Check

    func run(words: ClosedRange<Int>, instruction: String, expected: [ClipEffect.Kind], expectedZooms: Int = 0,
             undoOne: ClipEffect.Kind, offers: Int = 0, adjust: ClipEffect.Kind? = nil) async throws {
        guard let editor = harness.editor else { throw DebugRewriteSmoke.Failure.setup("no editor") }
        let app = harness.app
        let shell = app.shell
        harness.session?.close(); editor.rewrite = nil
        let connectorBefore = app.settings.values["llm.connector"]
        let fake = self.fake
        app.connectorOverride = { _ in fake }
        app.connectorConsentOverride = { _, _, _ in true }
        app.set("llm.connector", .string("claude-code"))
        app.detectedConnectorStatus["claude-code"] = .ready
        defer {
            app.connectorOverride = nil; app.connectorConsentOverride = nil
            app.settings.values["llm.connector"] = connectorBefore
            editor.agentChat.endEffectAdjustment()
        }
        let beforeEffects = editor.project.clipEffects
        let beforeZooms = editor.project.motionCues
        let syntheses = RewriteSmokeHTTP.script.withLock { $0.syntheses }
        let chat = editor.agentChat

        // 1. Select the words, then the selection bar's ✦ Ask Claude aims Chat at them.
        let wordIDs = editor.words[words].map(\.id)
        editor.selectedWordIDs = Set(wordIDs)
        let priorFocus = chat.focusRevision
        editor.openAskClaudeOnSelection()
        await record("select words \(words.lowerBound)\u{2013}\(words.upperBound), click [\u{2726} Ask Claude]", [
            Check(invariant: "A1", passed: shell.layout.chatVisible && chat.focusRevision == priorFocus + 1,
                  detail: "chat opened and focused"),
            Check(invariant: "A2", passed: chat.currentAim.kind == .words && chat.currentAim.wordIds == wordIDs && chat.attachments.isEmpty,
                  detail: "aim: \(chat.currentAim.kind), words: \(chat.currentAim.wordIds?.count ?? 0)"),
            Check(invariant: "A3", passed: await fake.requests.isEmpty, detail: "nothing is sent before Return"),
        ])

        // 2. Send the instruction in Chat.
        await chat.send(instruction)
        let requests = await fake.requests
        let turn = chat.turns.last
        let cards = turn.map { chat.effectCards(for: $0) } ?? []
        let kinds = editor.project.clipEffects.map(\.kind)
        var answerChecks = [
            Check(invariant: "A4", passed: requests.count == 1 && turn?.request.text == instruction,
                  detail: "\(requests.count) request(s), turn text \(turn?.request.text ?? "none")"),
            Check(invariant: "A5", passed: Set(kinds) == Set(expected) && kinds.count == expected.count && editor.project.motionCues.count == expectedZooms,
                  detail: "effects: \(kinds.map(\.rawValue)), zooms: \(editor.project.motionCues.count)"),
            Check(invariant: "A6", passed: cards.count == expected.count + expectedZooms && cards.allSatisfy { $0.state == .preview },
                  detail: "cards: \(cards.map { "\($0.title) \($0.state.rawValue)" })"),
        ]
        answerChecks.append(contentsOf: await renderChecks(editor))
        if offers > 0 {
            let offered = turn?.offers.filter { $0.state == .offered }.count ?? 0
            answerChecks.append(Check(invariant: "A9", passed: offered == offers && RewriteSmokeHTTP.script.withLock { $0.syntheses } == syntheses,
                                      detail: "\(offered) offer(s) wait for their click; no voice was made"))
        }
        await record("type '\(instruction)', send in Chat", answerChecks)
        guard let turn else { return }

        // 3. Adjust a card inline: nudge its start by 0.1 s (one undo step).
        if let adjust, let card = cards.first(where: { $0.effect?.kind == adjust }), let start = card.effect?.start {
            chat.beginEffectAdjustment(card, in: shell)
            chat.nudgeEffectBoundary(start: true, steps: 1)
            let moved = chat.effectCards(for: turn).first { $0.id == card.id }?.effect?.start ?? start
            await record("click [Adjust] on \(card.title), nudge its start", [
                Check(invariant: "A10", passed: abs(moved - start - 0.1) < 1e-6, detail: "start \(start) \u{2192} \(moved)"),
            ] + (await renderChecks(editor)))
            chat.endEffectAdjustment()
        }

        // 4. Undo one card: the others stay.
        if let card = chat.effectCards(for: turn).first(where: { $0.effect?.kind == undoOne }) {
            chat.undoEffect(card)
            let left = editor.project.clipEffects.map(\.kind)
            let state = chat.effectCards(for: turn).first { $0.id == card.id }?.state
            await record("click [Undo] on \(card.title)", [
                Check(invariant: "A11", passed: !left.contains(undoOne) && left.count == expected.count - 1 && state == .undone,
                      detail: "left: \(left.map(\.rawValue))"),
            ])
        }

        // 5. Undo all, then Redo.
        chat.undoAllEffects(in: turn)
        let afterUndoAll = editor.project.clipEffects == beforeEffects && editor.project.motionCues == beforeZooms
            && chat.effectCards(for: turn).allSatisfy { $0.state == .undone }
        await record("click [Undo all]", [
            Check(invariant: "A12", passed: afterUndoAll && chat.canRedoEffectUndo,
                  detail: "effects left: \(editor.project.clipEffects.count), zooms: \(editor.project.motionCues.count)"),
            Check(invariant: "A3", passed: await fake.requests.count == 1, detail: "undo sent nothing"),
        ])
        chat.redoEffectUndo()
        await record("click [Edit \u{203A} Redo]", [
            Check(invariant: "A13", passed: editor.project.clipEffects.count == expected.count - 1 && editor.project.motionCues.count == expectedZooms,
                  detail: "restored effects: \(editor.project.clipEffects.count), zooms: \(editor.project.motionCues.count)"),
        ])
    }

    /// The preview and the export carry the same effects (one render input path).
    private func renderChecks(_ editor: EditorModel) async -> [Check] {
        do {
            let preview = try await editor.renderRequest()
            let export = try await editor.renderRequest(target: .clip("clip-whole"))
            let same = preview.effects?.effects == export.effects?.effects && !(preview.effects?.effects.isEmpty ?? true)
            return [Check(invariant: "A8", passed: same, detail: "preview and export effects: \(preview.effects?.effects.map(\.id) ?? [])")]
        } catch {
            return [Check(invariant: "A8", passed: false, detail: "render request failed: \(error)")]
        }
    }

    /// Lays the Agent Chat view out offscreen and records the step; a failing step keeps a PNG of the chat.
    private func record(_ action: String, _ checks: [Check]) async {
        guard let editor = harness.editor else { return }
        let chat = editor.agentChat
        let turn = chat.turns.last
        var snapshot = DebugRewriteSmoke.Snapshot()
        snapshot.state = turn == nil ? "composing" : "answered"
        snapshot.headline = turn?.summary ?? "Chat"
        snapshot.texts = turn.map { chat.effectCards(for: $0).map { "\($0.title): \($0.state.rawValue)" } } ?? []
        snapshot.footer = chat.adjustingEffectCard == nil ? "Ask again" : "Ask again \u{00B7} Done"
        snapshot.textFields = 1
        let host = NSHostingView(rootView: AnyView(AgentChatView(chat: chat, shell: harness.app.shell).frame(width: 360).sceneAccent()))
        host.frame = CGRect(x: 0, y: 0, width: 360, height: 900)
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        let index = harness.steps.count + 1
        var capture: String?
        if checks.contains(where: { !$0.passed }), let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let name = "rewrite-smoke-\(harness.scenario)-step\(index).png"
            if let png = bitmap.representation(using: .png, properties: [:]), (try? png.write(to: harness.directory.appendingPathComponent(name))) != nil {
                capture = name
            }
        }
        harness.steps.append(DebugRewriteSmoke.Step(index: index, action: action, snapshot: snapshot, checks: checks, capture: capture))
        DebugRewriteSmoke.progress("\(harness.scenario) step \(index) \u{00B7} \(action.prefix(60))")
    }
}
#endif
