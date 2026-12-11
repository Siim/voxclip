import AppKit
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipTestSupport
@testable import VoxClip

private struct ChatTestKeys: ProviderKeyStore {
    func hasKey(for provider: String) async -> Bool { false }
    func save(_ value: String, for provider: String) async throws { throw SecretError.disabled }
}

@MainActor final class AgentChatViewTests {
    @Test func changesViewKeepsItsSelectionAndKeepsOnlySafeRows() throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        let chat = editor.agentChat
        #expect(chat.reviewTab == .chat)
        #expect(chat.reviewRows.isEmpty)
        chat.reviewTab = .changes

        let url = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/pending-turn.voxclip")
        let fixture = try ProjectJSON.decode(Data(contentsOf: url))
        var thread = try #require(fixture.agentThread)
        var flagged = try #require(thread.turns.first?.changes.first)
        flagged.id = "flagged"
        flagged.check = "Listen for a rough join."
        flagged.review = .needsYou
        thread.turns[0].changes.append(flagged)
        var project = editor.project
        project.schemaVersion = 8
        project.agentThread = thread
        editor.replace(project, name: "Fixture review rows")

        #expect(chat.reviewTab == .changes)
        #expect(chat.reviewRows.filter { $0.state == .needsYou }.count == 1)
        let row = try #require(chat.reviewRows.first { $0.change.id == "flagged" })
        chat.openReviewRow(row)
        #expect(chat.proposalCursor?.changeID == flagged.id)
        chat.keepSafeReviewRows()
        #expect(chat.reviewRows.map(\.state) == [.kept, .needsYou])
    }

    @Test func openingAWordCutSeeksTheJoinAndRevealsItsWord() async throws {
        let editor = try open(syntheticWords: true)
        defer { editor.close() }
        await editor.start()
        let scope = try #require(editor.scopeBounds)
        let keptWords = editor.words[scope].filter { $0.kind == .word && !editor.cutWordIDs.contains($0.id) }
        let earlier = try #require(keptWords.dropFirst().first)
        let word = try #require(keptWords.dropFirst(5).first)
        var before = editor.project
        before.edits.cutWordIds.append(earlier.id)
        var after = before
        after.edits.cutWordIds.append(word.id)
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "cut-word",
                                                        label: "Cut an aside", undoName: "Cut word"))
        editor.replace(after, name: "Chat proposal", fromAgentChat: true)
        editor.showsCuts = false
        let timeline = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == timeline })
        let join = timeline.mapTime(word.start)
        try #require(join > 0 && join < word.start)
        let scroll = editor.scopeScrollRevision

        editor.agentChat.openReviewRow(.init(turnID: "fixture", change: change, state: .applied))

        #expect(editor.agentChat.proposalFocus?.time == join)
        #expect(await TestDeadline.until(timeout: .seconds(2)) { abs(editor.preview.editedTime - join) < 0.001 })
        #expect(editor.selectedWordIDs == [word.id])
        #expect(editor.scopeScrollRevision > scroll)
        #expect(editor.outlineScrollWordID == word.id)
    }

    @Test func changesRowsAnnounceStateSeparatelyFromTheMarker() {
        let change = AgentChange(id: "zoom", label: "Move closer", undoName: "Zoom", patch: [])
        let applied = AgentChatViewModel.ReviewRow(turnID: "fixture", change: change, state: .applied)
        #expect(applied.accessibilityLabel(time: "0:02", marker: "Zoom") == "0:02, Move closer, Applied, Zoom")

        var flagged = change
        flagged.check = "Check the framing."
        let waiting = AgentChatViewModel.ReviewRow(turnID: "fixture", change: flagged, state: .needsYou)
        #expect(waiting.accessibilityLabel(time: "0:02", marker: "Zoom") == "0:02, Move closer, Needs you, Zoom, Check the framing.")
    }

    @Test func projectGroupSuggestionIsPrivateUnmeteredAndOptIn() async throws {
        struct NoKeys: KeyProvider {
            func key(for provider: String) async throws -> String? { nil }
        }
        let shared = try SharedResources.locate()
        let runner = LLMRunner(keys: NoKeys(), catalog: try LLMCatalog(shared: shared), log: RedactingLogger(homeDirectory: "/offline"))
        let unmetered = ScriptedConnector(replies: [.object(["group": .string("Product tips")])])
        let metered = ScriptedConnector(authMethod: "api_key", replies: [])
        let title = "Desk notes"
        let opening = (1...24).map { "word\($0)" }
        let words = opening + ["never send these words"]
        for connector in [nil, metered] as [ScriptedConnector?] {
            let result = try await ProjectGroupSuggestion.suggest(shared: shared, runner: runner, connector: connector, model: "fixture", title: title, words: words)
            #expect(result == nil)
        }
        #expect(await metered.requests.isEmpty)
        let result = try await ProjectGroupSuggestion.suggest(shared: shared, runner: runner, connector: unmetered, model: "fixture", title: title, words: words)
        let requests = await unmetered.requests
        let request = try #require(requests.first)
        let payload = try JSONDecoder().decode([String: String].self, from: Data(request.instruction.utf8))
        #expect(requests.count == 1 && request.cachedBlock == nil && request.images.isEmpty)
        #expect(payload == ["title": title, "firstWords": opening.joined(separator: " ")])
        let name = try #require(result)
        #expect(name == "Product tips")
        var groups = ProjectGroups(nil)
        let created = groups.create("product tips")
        let id = try #require(created)
        #expect(groups.entries.first?.projects.isEmpty == true)
        let accepted = groups.acceptSuggestion(name, project: .init(id: "desk", path: nil))
        #expect(accepted && groups.entries.map(\.id) == [id] && groups.entries.first?.projects.map(\.id) == ["desk"])
    }

    private let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    deinit { try? FileManager.default.removeItem(at: dataRoot) }

    private func open(_ connector: ScriptedConnector? = nil, withThreeTakes: Bool = false, thin: Bool = false, syntheticWords: Bool = false) throws -> EditorModel {
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector ?? ScriptedConnector(replies: []) }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        var project: Project
        if withThreeTakes {
            let vectors = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtures.appendingPathComponent("agent-chat/suggestion-cases.json")))
            project = try ProjectJSON.decode(JSONEncoder().encode(vectors[ai: "projects"][ai: "three"]))
        } else {
            project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/clip-from-long-take.voxclip")))
        }
        if syntheticWords, var transcript = project.transcript {
            for index in transcript.words.indices { transcript.words[index].text = "Lantern \(index + 1)" }
            project.transcript = transcript
        }
        if thin {
            project.transcript?.words = [
                TimedWord(id: "first", text: "Copper", start: 0, end: 0.3),
                TimedWord(id: "gap", text: "[unlabeled speech]", kind: .unlabeledSpeech, start: 0.3, end: 12),
                TimedWord(id: "last", text: "lanterns", start: 12, end: 12.4)
            ]
        }
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        if let connector { app.set("llm.connector", .string(connector.id.rawValue)) }
        return editor
    }

    private func call(_ name: String, _ args: [String: JSONValue]) -> JSONValue {
        .object(["tool": .string(name), "args": .object(args)])
    }

    private func proposal(_ title: String, word: Int, font: String? = nil) -> JSONValue {
        var args: [String: JSONValue] = [
            "newClip": .object(["kind": .string("story"), "title": .string(title)]),
            "parts": .array([word + 1, word].map { .object(["startWord": .number(Double($0)), "endWord": .number(Double($0))]) }),
            "reason": .string("Keep the result.")
        ]
        if let font { args["font"] = .object(["family": .string(font), "weight": .number(400)]) }
        return call("propose_timeline", args)
    }

    private func reply(_ calls: [JSONValue], done: Bool = true) -> JSONValue {
        .object(["say": .string("Here is the cut."), "calls": .array(calls), "done": .bool(done)])
    }

    @Test(arguments: [false, true])
    func legacyMultiRecordingExportStaysCurrent(withAgentThread: Bool) throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        var fixture = editor.project
        if withAgentThread { fixture.agentThread = .init(id: "thread") }
        try #require(ProjectClock.build(fixture).regions.count > 1)
        editor.replace(fixture, name: "Fixture export project")
        let target = ExportTarget.fullEdit
        let legacy = "00769807358ed0b3edb672c365aabeca8d976b6b1b7ddd0133e8b0e4b5d71b39"
        try editor.app.exportLedger.record(.init(projectID: fixture.id, targetID: ExportLedger.targetID(target),
            exportedAt: Date(), planFingerprint: legacy, styleId: fixture.captions.styleId,
            aspect: fixture.export.aspect, outputPath: ""))

        #expect(editor.exportRowStatus(target: target) == .exported)
        if !withAgentThread {
            let current = try ExportFingerprint.value(editor.project, target: target)
            #expect(current == legacy)
        }

        fixture.export.quality = .high
        editor.replace(fixture, name: "Fixture quality change")
        #expect(editor.exportRowStatus(target: target) == .changed)
    }

    @Test func openingChatWithoutAnAgentLeavesTheProjectUnchanged() throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        let before = editor.project
        let chat = editor.agentChat
        #expect(chat.turns.isEmpty)
        #expect(chat.chips.filter { !$0.prompt.isEmpty && !$0.id.hasPrefix("shape-") }.count == 4)
        #expect(chat.chips.filter { $0.id.hasPrefix("shape-") }.count == 4)
        #expect(chat.disabledReason == "Choose an AI in Settings › AI to chat. Start from a recording, the panels and Export work without one.")
        #expect(editor.project == before)
        #expect(!editor.document.isDocumentEdited)
    }

    @Test func askClaudeOpensChatWithTheSelectionRatherThanTheLegacyPanel() throws {
        let editor = try open()
        defer { editor.close() }
        let clip = try #require(editor.project.edits.clips.first)
        editor.openAskClaude(clip: clip.id)
        #expect(editor.app.shell.panelJob(for: editor) == .transcript)
        #expect(!PanelJob.allCases.map(\.rawValue).contains("askClaude"))
        #expect(editor.agentChat.currentAim == .clip(clip.id))
        #expect(editor.agentChat.focusRevision == 1)
        let first = try #require(editor.project.transcript?.words.first)
        editor.openAskClaude(.init(scope: .words(0...0), clipID: nil))
        #expect(editor.agentChat.currentAim.wordIds == [first.id])
        editor.openAskClaude(.init(scope: .time(first.start...max(first.end, first.start + 0.1)), clipID: nil))
        #expect(editor.agentChat.currentAim.kind == .range)
        #expect(editor.agentChat.focusRevision == 3)
    }

    @Test func localConnectorAskClaudeFocusesChatWithWordsClipAndRange() throws {
        let editor = try open(ScriptedConnector(id: .ollama, replies: []))
        defer { editor.close() }
        #expect(editor.canAskClaude)
        let word = try #require(editor.words.first)
        editor.selectedWordIDs = [word.id]
        editor.openAskClaudeOnSelection()
        #expect(editor.agentChat.currentAim.wordIds == [word.id])

        let clip = try #require(editor.project.edits.clips.first)
        editor.openAskClaude(clip: clip.id)
        #expect(editor.agentChat.currentAim == .clip(clip.id))

        #expect(editor.setScope(clip.id))
        let clipWord = try #require(editor.words.first { $0.id == clip.startWordId })
        #expect(editor.setTimelineRange(source: clipWord.start...clipWord.end, anchor: clipWord.start))
        editor.askClaudeOnTimelineRange()
        #expect(editor.agentChat.currentAim.kind == .range)
        #expect(editor.app.shell.panelJob(for: editor) == .transcript)
        #expect(!PanelJob.allCases.map(\.rawValue).contains("askClaude"))
        #expect(editor.agentChat.focusRevision == 3)
    }

    @Test func plainAskReplacesSelectionContextButKeepsManualAttachments() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        let panel = AgentTurn.Context(kind: .panel, panel: "captions")
        let clip = try #require(editor.project.edits.clips.first)
        chat.attach(panel)
        editor.openAskClaude(clip: clip.id)
        editor.openAskClaude(.init(scope: .words(0...0), clipID: nil))
        #expect(chat.currentAim.kind == .words)
        #expect(chat.attachments == [panel])
        editor.openAskClaude(.init(scope: .clip(clip.id), clipID: clip.id))
        #expect(chat.currentAim == .clip(clip.id))
        #expect(chat.attachments == [panel])
    }

    @Test func timelineAskKeepsExactBoundsWithAndWithoutWords() throws {
        let editor = try open()
        defer { editor.close() }
        let clip = try #require(editor.project.edits.clips.first)
        let word = try #require(editor.words.first { $0.id == clip.startWordId })
        #expect(editor.setScope(clip.id))
        let partialWord = (word.start + 0.02)...(word.end - 0.02)
        #expect(editor.setTimelineRange(source: partialWord, anchor: partialWord.lowerBound))
        let marked = try #require(editor.timelineAskClaudeTimeRange)
        editor.askClaudeOnTimelineRange()
        #expect(editor.agentChat.currentAim == editor.chatRangeAim(marked, clipID: clip.id))

        #expect(editor.setScope(nil))
        #expect(editor.setTimelineRange(source: 0.1...0.28, anchor: 0.1))
        let silent = try #require(editor.timelineAskClaudeTimeRange)
        editor.askClaudeOnTimelineRange()
        #expect(editor.agentChat.currentAim == editor.chatRangeAim(silent, clipID: nil))
    }

    @Test func focusChatAttachesPartsLaneItemsAndSilentRanges() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Result" })
        let part = try #require(clip.parts?.first)
        #expect(editor.setScope(clip.id))
        editor.selectTimelineItems([.part(part.id)])
        editor.app.shell.focusChat(for: editor)
        #expect(chat.attachments.contains { $0.kind == .part && $0.clipId == clip.id && $0.part == 1 })

        editor.selectTimelineItems([.music("test-music")])
        editor.app.shell.focusChat(for: editor)
        #expect(chat.attachments.last == .init(kind: .laneItem, clipId: clip.id, itemId: "test-music", itemKind: "music"))

        editor.selectTimelineItems([])
        let opening = try #require(editor.words.first { $0.id == part.startWordId })
        editor.askClaudeTimeRange = opening.start...opening.end
        editor.app.shell.focusChat(for: editor)
        #expect(chat.currentAim.kind == .range && chat.focusRevision == 3)
    }

    @Test func findHighlightsPendingAgentWordsWithoutLosingTheirUnderline() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        #expect(editor.setScope(nil))
        await editor.agentChat.send("Reorder these words")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Result" })
        let part = try #require(clip.parts?.first)
        let word = editor.words[try #require(editor.index(part.startWordId))]
        #expect(editor.setScope(clip.id))
        let coordinator = TranscriptTextView.Coordinator(model: editor)
        let scroll = TranscriptTextView.makeScrollView(model: editor, coordinator: coordinator)
        try #require(scroll.documentView is TranscriptNSTextView)
        TranscriptTextView.render(editor, coordinator: coordinator)
        let renderer = coordinator.renderer
        let pendingTint = DesignValues.nsColor("ai.tint")
        try #require(renderer.attributes[word.id]?[.vcUnderlineColor] as? NSColor == pendingTint)

        editor.query = word.text
        TranscriptTextView.render(editor, coordinator: coordinator)
        #expect(renderer.attributes[word.id]?[.backgroundColor] as? NSColor == DesignValues.nsColor("pause.background"))
        #expect(renderer.attributes[word.id]?[.vcUnderlineColor] as? NSColor == pendingTint)
    }

    #if DEBUG
    @Test(.timeLimit(.minutes(1))) func aProjectSwitchDoesNotStopChat() async throws {
        let (entered, start) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let done = reply([])
        let seed = try open(ScriptedConnector(script: [{ _, model in
            start.yield(())
            for await _ in released { break }
            return .init(object: done, model: model, stop: .complete)
        }]))
        let shell = WorkspaceShell(app: seed.app)
        await shell.attachForTesting(seed.document, selection: .fullTake, preview: DemoPreviewEngine())
        let editor = try #require(shell.editor)
        defer { editor.close(); shell.editor?.close(); seed.close() }
        editor.mediaResolved = true; editor.refresh()
        let sending = Task {
            defer { start.finish() }
            await editor.agentChat.send("Check these cuts")
        }
        for await _ in entered { break }
        defer { release.finish() }
        try #require(editor.agentChat.isRunning)
        #expect(await shell.openProject(at: dataRoot.appendingPathComponent("Other.voxclip")) == false)
        #expect(shell.editor === editor)
        #expect(shell.leaveNoticeAction == "Stop Chat")
        #expect(editor.agentChat.isRunning)
        release.yield(())
        await sending.value
    }
    #endif

    @Test func retriesARefusedProposalAfterTheEditorRefreshes() async throws {
        let (entered, start) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let rejected = reply([proposal("Rejected cut", word: 14, font: "Unbundled Test Font")], done: false)
        let retried = reply([proposal("Retried cut", word: 14)])
        let followUp = reply([])
        let editor = try open(ScriptedConnector(script: [
            { _, model in .init(object: rejected, model: model, stop: .complete) },
            { _, model in
                start.yield(())
                for await _ in released { break }
                return .init(object: retried, model: model, stop: .complete)
            },
            { _, model in .init(object: followUp, model: model, stop: .complete) }
        ]))
        defer { editor.close() }

        let sending = Task { await editor.agentChat.send("Make a cut with captions") }
        for await _ in entered { break }
        #expect(editor.agentChat.stopAvailable)
        let startedAt = try #require(editor.agentChat.activity.startedAt)
        #expect(editor.agentChat.elapsedTime(at: startedAt.addingTimeInterval(7)) == 7)
        let header = try #require(editor.agentChat.workingHeader(at: startedAt.addingTimeInterval(7), reduceMotion: false))
        #expect(header.title == "Working · 0:07")
        #expect(header.spokenLabel == "Working, 7 seconds")
        #expect(header.thought == nil)
        #expect(header.animates)
        #expect(editor.agentChat.workingHeader(at: startedAt.addingTimeInterval(7), reduceMotion: true)?.animates == false)
        #expect(editor.agentChat.activity.finishedSteps.map(\.step.labelKey) == ["propose_timeline"])
        var saved = editor.project
        saved.modifiedAt = saved.modifiedAt.addingTimeInterval(60)
        editor.replace(saved, name: "Chat proposal", fromAgentChat: true)
        release.yield(())
        await sending.value

        let turn = try #require(editor.agentChat.turns.last)
        #expect(turn.steps.map(\.ok) == [false, true])
        #expect(!editor.agentChat.stopAvailable)
        #expect(editor.agentChat.activity.state == .finished)
        #expect(editor.agentChat.activity.finishedSteps.map(\.step.labelKey) == ["propose_timeline", "propose_timeline"])
        #expect(editor.agentChat.foldedActivitySummary?.range(of: #"^2 steps · [0-9]+:[0-5][0-9]$"#, options: .regularExpression) != nil)
        #expect(editor.agentChat.stepAnnouncement?.text == "Proposing the edit")
        #expect(editor.agentChat.stepAnnouncement?.priority == .low)
        #expect(editor.agentChat.workingHeader(at: Date(), reduceMotion: false) == nil)
        let folded = try #require(editor.agentChat.stepPresentation(for: turn, compact: false).foldedLabel)
        #expect(folded == editor.agentChat.foldedActivitySummary)
        #if DEBUG
        #expect(editor.announcements.filter { $0 == "Proposing the edit" }.count == 2)
        #endif
        #expect(turn.steps.first?.digest.contains("Choose a bundled caption font.") == true)
        #expect(turn.state == .pending)
        #expect(editor.project.edits.clips.contains { $0.title == "Retried cut" })
        await editor.agentChat.send("Look again")
        #expect(editor.agentChat.turns.count == 2)
        let previous = editor.agentChat.stepPresentation(for: turn, compact: false)
        #expect(previous.visible.isEmpty)
        #expect(previous.folded.map(\.ok) == [false, true])
        #expect(previous.foldedLabel == folded)
    }

    @Test func presentsParallelWorkerStateWithoutAnnouncingEveryTick() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        let start = Date(timeIntervalSince1970: 0)
        let workers = AgentChatWorkers()
        let series = workers.begin(clipIDs: ["waiting-clip", "failed-clip"])
        workers.report(.planning(clip: 0, of: 2), in: series, at: start)
        workers.report(.planning(clip: 1, of: 2), in: series, at: start)
        workers.report(.waitingForRateLimit(clip: 0, retryInSeconds: 12), in: series, at: start.addingTimeInterval(2))
        workers.report(.failed(clip: 1, of: 2), in: series, at: start.addingTimeInterval(3))
        chat.updateWorkerActivity(workers.snapshot)

        let header = try #require(chat.workingHeader(at: start.addingTimeInterval(4), reduceMotion: true))
        #expect(header.agentCount == "2 agents in this turn")
        #expect(header.workers.map(\.state) == ["Waiting for Claude (rate limited) · retry in 0:10", "Failed"])
        #expect(header.workers.map(\.elapsed) == ["0:04", "0:03"])
        #expect(header.workers[1].spokenLabel == "Clip 2, Failed, 3 seconds")
        #expect(chat.activeWorkerClipIDs == ["waiting-clip"])
        let update = try #require(chat.workingHeader(at: start.addingTimeInterval(5), reduceMotion: true))
        #expect(update.workers[0].state.hasSuffix("0:09"))
        #expect(update.workers.map(\.announcement) == header.workers.map(\.announcement))
        workers.report(.failed(clip: 0, of: 2), in: series, at: start.addingTimeInterval(6))
        chat.updateWorkerActivity(workers.snapshot)
        let terminal = try #require(chat.workingHeader(at: start.addingTimeInterval(20), reduceMotion: false))
        #expect(terminal.title == nil && !terminal.animates)
        #expect(terminal.workers.map(\.state) == ["Failed", "Failed"])
        #expect(terminal.workers.map(\.elapsed) == ["0:06", "0:03"])
    }

    @Test func streamsThinkingInTheWorkingHeaderAndClearsItOnCompletion() async throws {
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let response = reply([])
        let script: [ScriptedConnector.Reply] = [{ request, model in
            await request.thoughtObserver?.publish("  Checking the opening sentence  ")
            enter.yield(())
            for await _ in released { break }
            return .init(object: response, model: model, stop: .complete)
        }]
        let editor = try open(ScriptedConnector(script: script))
        defer { editor.close() }
        let chat = editor.agentChat
        let start = Date.now.addingTimeInterval(-5)
        let batch = [
            AgentChatActivity.Worker(id: "done-clip", clipNumber: 1, state: .done, startedAt: start, endedAt: start.addingTimeInterval(1)),
            AgentChatActivity.Worker(id: "failed-clip", clipNumber: 2, state: .failed, startedAt: start, endedAt: start.addingTimeInterval(2))
        ]
        chat.updateWorkerActivity(batch)
        #expect(chat.workingHeader(at: .now, reduceMotion: true)?.workers.map(\.state) == ["Done", "Failed"])
        let sending = Task { await chat.send("Check this cut") }
        for await _ in entered { break }
        #expect(chat.workingHeader(at: .now, reduceMotion: true)?.thought == "Checking the opening sentence")
        #expect(chat.workingHeader(at: .now, reduceMotion: true)?.step == "Waiting for the agent")
        #expect(chat.workingHeader(at: .now, reduceMotion: true)?.workers.isEmpty == true)
        release.yield(())
        await sending.value
        #expect(chat.workingHeader(at: .now, reduceMotion: true) == nil)
        chat.updateWorkerActivity([])
        chat.updateWorkerActivity(batch)
        #expect(chat.workingHeader(at: .now, reduceMotion: true)?.workers.count == 2)
        #expect(chat.activity.thoughtSummary.isEmpty)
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

    @Test func shapeIdeasSendChatNotesAndStayVisibleWhenDisabled() async throws {
        let connector = ScriptedConnector(replies: [reply([proposal("Result", word: 14)])])
        let editor = try open(syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        let path = try SharedResources.locate().root.appendingPathComponent("data/agent-shape-chips.json")
        let catalog = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: path))
        let ideas = catalog[ai: "ideas"].aiArray
        let chips = chat.chips.filter { $0.id.hasPrefix("shape-") }
        #expect(chips.map(\.id) == ideas.compactMap { $0[ai: "id"].aiString })
        #expect(chips.map(\.label) == ideas.compactMap { $0[ai: "label"].aiString })
        #expect(chips.allSatisfy { !$0.enabled && $0.reason?.hasPrefix("Choose an AI") == true })

        editor.app.connectorOverride = { _ in connector }
        editor.app.set("llm.connector", .string(connector.id.rawValue))
        let story = try #require(chat.chips.first { $0.id == "shape-story" })
        #expect(story.enabled)
        await chat.useChip(story)
        #expect(chat.turns.last?.request.text == story.label)

        var empty = editor.project
        empty.transcript?.words = []
        _ = editor.replace(empty, name: "Remove fixture words")
        let disabled = chat.chips.filter { $0.id.hasPrefix("shape-") }
        #expect(disabled.map(\.id) == chips.map(\.id))
        #expect(disabled.allSatisfy { !$0.enabled && $0.reason == catalog[ai: "noWordsReason"].aiString })
    }

    @Test func workspaceActionsStayFindableWithoutAnAgent() throws {
        let editor = try open()
        defer { editor.close() }
        let path = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/workspace-actions.json")
        let expected = try JSONDecoder().decode([[String: JSONValue]].self, from: Data(contentsOf: path))
        #expect(AgentSuggestions.WorkspaceAction.allCases.filter { $0.edit != nil }.map { JSONValue.string($0.rawValue) }
            == expected.filter { $0["selection"] == .bool(true) }.compactMap { $0["id"] })
        for action in expected {
            let chip = try #require(editor.agentChat.chips.first { .string($0.id) == action["id"] })
            #expect(.string(chip.label) == action["label"])
            if !chip.enabled { #expect(chip.reason?.isEmpty == false) }
        }
    }

    @Test(arguments: [false, true]) func findClipsChipOpensTheMenuFlow(thin: Bool) async throws {
        let editor = try open(ScriptedConnector(replies: []), thin: thin)
        defer { editor.close() }
        #expect(editor.hasThinTranscript == thin)
        editor.instruction = "Show the lanterns."

        let chat = editor.agentChat
        let chip = try #require(chat.chips.first { $0.id == "find-clips" })
        #expect(chat.chipReason(chip) == nil)
        await chat.useChip(chip)

        #expect(editor.showFindClips)
        #expect(!editor.finding)
        #expect(editor.instruction == "Show the lanterns.")
    }

    @Test func openClipsWithManyFillersHaveOneLocalCutFillersChip() throws {
        let editor = try open()
        defer { editor.close() }
        for number in 10...13 {
            editor.apply(.correct(id: "w\(number)", text: "um"), name: "Fixture filler")
        }

        let chips = editor.agentChat.chips.filter { $0.id == "cut-fillers" }
        try #require(chips.count == 1)
        #expect(chips[0].label == "Cut Fillers")
        #expect(chips[0].prompt.isEmpty)
    }

    @Test func aLocalChipAndSelectionEditsKeepOrdinaryUndoWithoutSending() async throws {
        let editor = try open()
        defer { editor.close() }
        let undo = UndoManager()
        editor.setScope(nil)
        let selected = editor.words[0].id, outside = editor.words[2].id
        editor.apply(.correct(id: selected, text: "um"), name: "Fixture filler")
        editor.apply(.correct(id: outside, text: "um"), name: "Fixture filler")
        editor.select(selected)
        let before = editor.project.edits
        editor.undoManager = undo
        let chat = editor.agentChat
        let chip = try #require(chat.chips.first { $0.id == "cut-fillers" })
        #expect(chat.chipReason(chip) == nil)
        await chat.useChip(chip)
        #expect(editor.cutWordIDs.isSuperset(of: [selected, outside]))
        #expect(chat.turns.isEmpty)
        undo.undo()
        #expect(editor.project.edits.cutWordIds == before.cutWordIds)
        #expect(editor.project.edits.corrections == before.corrections)
        editor.select(selected)
        editor.runWorkspaceEdit(.cutFillers, selection: true)
        #expect(editor.cutWordIDs == Set(before.cutWordIds).union([selected]))
        editor.runWorkspaceEdit(.restoreCuts, selection: true)
        #expect(editor.project.edits.cutWordIds == before.cutWordIds)
        #expect(editor.project.edits.corrections == before.corrections)
        let pause = try #require(editor.pauses.first)
        editor.apply(.restoreSelection(ids: [pause.id]), name: "Fixture pause")
        let cutPauses = Set(editor.project.edits.cutPauseIds)
        editor.select(editor.words[pause.afterIndex].id)
        editor.select(editor.words[pause.afterIndex + 1].id, extend: true)
        editor.runWorkspaceEdit(.tightenPauses, selection: true)
        #expect(Set(editor.project.edits.cutPauseIds) == cutPauses.union([pause.id]))
    }

    @Test func aPendingTurnNamesThePartTrimmedByHand() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        await editor.agentChat.send("Make a clip")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Result" })
        let part = try #require(clip.parts?.first)
        let end = try #require(editor.words.firstIndex { $0.id == part.endWordId }) + 1
        #expect(editor.applyRecordingEdit(.trimPart(clipId: clip.id, partId: part.id, startWordId: part.startWordId, endWordId: editor.words[end].id)))
        let event = try #require(editor.agentChat.turns.last?.events.last)
        #expect(event.kind == .hand && event.undoName == "Trim part")
        #expect(event.target.hasPrefix("part 1"))
    }

    @Test func pendingTurnLogsWordEditsAndControlsOnlyForTheOpenClip() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        await editor.agentChat.send("Make a clip")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Result" })
        let part = try #require(clip.parts?.first)
        let outside = try #require(editor.words.first { word in
            word.kind == .word && !clip.playParts.contains { $0.startWordId == word.id || $0.endWordId == word.id }
        })
        #expect(editor.setScope(clip.id))
        let eventCount = try #require(editor.agentChat.turns.last?.events.count)
        editor.apply(.correct(id: outside.id, text: "Outside"), name: "Correct spelling")
        #expect(editor.agentChat.turns.last?.events.count == eventCount)
        editor.apply(.correct(id: part.startWordId, text: "Inside"), name: "Correct spelling")
        #expect(editor.setSpeed(1.25))
        let events = try #require(editor.agentChat.turns.last?.events)
        #expect(events.dropFirst(eventCount).map(\.undoName) == ["Correct spelling", "Change speed"])
    }

    @Test func inlineHandEditUndoPreservesUnrelatedEditsAndRefusesConflicts() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Result" })
        let wordID = try #require(clip.parts?.first?.startWordId)
        #expect(editor.setScope(clip.id))
        let original = editor.project.edits.corrections[wordID]
        editor.apply(.correct(id: wordID, text: "First"), name: "Correct spelling")
        let turn = try #require(chat.turns.last)
        let index = try #require(turn.events.indices.last)
        let event = turn.events[index]
        #expect(editor.setSpeed(1.25))
        #expect(chat.handEditUndoReason(turn.id, at: index, event: event) == nil)
        editor.apply(.correct(id: wordID, text: "Second"), name: "Correct spelling")
        let newer = try #require(chat.turns.last?.events)
        let newerIndex = try #require(newer.indices.last)
        #expect(chat.handEditUndoReason(turn.id, at: index, event: event) != nil)
        chat.undoHandEdit(turn.id, at: index, event: event)
        #expect(editor.project.edits.corrections[wordID] == "Second")
        chat.undoHandEdit(turn.id, at: newerIndex, event: newer[newerIndex])
        #expect(editor.project.edits.corrections[wordID] == "First")
        chat.undoHandEdit(turn.id, at: index, event: event)
        #expect(editor.project.edits.corrections[wordID] == original)
        #expect(editor.currentClipControls?.speed == 1.25)
        #expect(chat.turns.last?.isPending == true)
        #expect(chat.turns.last?.events.contains(event) == false)
    }

    #if DEBUG
    @Test func chatAnnouncesEachActiveStepOnceEvenWithRepeatedProgressText() async throws {
        let progress = reply([], done: false)
        let editor = try open(ScriptedConnector(replies: [progress, progress, reply([proposal("Result", word: 14)])]))
        defer { editor.close() }

        await editor.agentChat.send("Make a clip")

        #expect(editor.announcements.filter { $0.hasPrefix("Claude is working") } == [
            "Claude is working, step 1.",
            "Claude is working, step 2.",
            "Claude is working, step 3."
        ])
    }

    @Test func chatAnnouncesTurnAndDecisionTransitionsOnce() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let turn = try #require(chat.turns.last)
        #expect(editor.announcements.filter { $0 == "Claude is working, step 1." }.count == 1)
        #expect(editor.announcements.filter { $0.hasPrefix("Claude proposed ") && $0.hasSuffix("pending. Keep, Undo.") }.count == 1)
        chat.keep(turn.id)
        #expect(editor.lastAnnouncement == "You kept 1 turn.")
        chat.undo(turn.id)
        if let plan = chat.undoConfirmation { chat.applyUndo(plan) }
        #expect(editor.lastAnnouncement?.hasPrefix("You undid ") == true)
    }
    #endif

    @Test func effectCardsFollowScriptedTimelineProposals() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("motionTitle", "text", .string("Copper lantern")), ("zoom", "scale", .number(1.2))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Overlay a title and zoom in")
        let turn = try #require(chat.turns.last)
        let cards = chat.effectCards(for: turn)
        #expect(Set(cards.map(\.title)) == ["Overlay text", "Zoom"])
        #expect(cards.allSatisfy { $0.state == .preview && $0.start < $0.end })
        #expect(cards.first { $0.title == "Overlay text" }?.effect?.text == "Copper lantern")
        let overlay = try #require(cards.first { $0.title == "Overlay text" })
        let library = try editor.app.openStyleKitLibrary()
        let before = try library.kit(id: StyleKit.migrationID)
        let projectBeforeSaving = editor.project
        #expect(chat.saveToStyleKit(overlay) == "Saved to My style")
        let saved = try library.kit(id: StyleKit.migrationID)
        #expect(saved?.version == (before?.version ?? 0) + 1)
        #expect(saved?.effectTemplates?.values.contains { $0[ai: "text"] == .string("Copper lantern") } == true)
        #expect(editor.project == projectBeforeSaving)
        var secondary = try #require(saved)
        secondary.id = "evening"
        try library.save(secondary)
        var useKit = editor.project
        useKit.styleKit = secondary
        editor.replace(useKit, name: "Use style kit")
        #expect(chat.styleKitSaveReason(overlay) == nil)
        let invalidated = Mutex(false)
        withObservationTracking { _ = chat.styleKitSaveReason(overlay) } onChange: { invalidated.withLock { $0 = true } }
        try library.remove(id: secondary.id)
        editor.app.styleKitRevision += 1
        #expect(invalidated.withLock { $0 })
        #expect(StyleKit.effectPart(overlay) != nil)
        #expect(chat.styleKitSaveReason(overlay) == "Your style kit was deleted. Pick a kit to save to.")
        #expect(chat.saveToStyleKit(overlay) == chat.styleKitSaveReason(overlay))
    }

    private func effectProposal(_ effects: [(String, String, JSONValue)]) -> JSONValue {
        call("propose_timeline", ["clipId": .string("clip-2f1c"), "reason": .string("Highlight the lantern."),
            "effects": .array(effects.map { kind, payload, value in
                .object(["kind": .string(kind), "startWord": .number(10), "endWord": .number(11),
                         "reason": .string("Highlight the lantern."), payload: value])
            })])
    }

    @Test func chatCanProposeBlurEmojiAndBundledSound() async throws {
        let rect: JSONValue = .object(["x": .number(0.1), "y": .number(0.2), "width": .number(0.25), "height": .number(0.3)])
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("blur", "rect", rect), ("emojiPop", "text", .string("⭐")), ("soundEffect", "query", .string("pop"))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Blur the left side, add a star and play a pop")
        let turn = try #require(chat.turns.last)
        let cards = chat.effectCards(for: turn)
        #expect(cards.first { $0.title == "Blur" }?.effect?.rect == .init(x: 0.1, y: 0.2, width: 0.25, height: 0.3))
        #expect(cards.first { $0.title == "Emoji" }?.effect?.text == "⭐")
        let sound = try #require(cards.first { $0.title == "Sound effect" }?.effect?.sound)
        #expect(sound.source == .bundled && sound.id == "pop")
    }

    @Test func blurCardAdjustsFaceFreeBoxAndTimingOneStepAtATime() async throws {
        let rect: JSONValue = .object(["x": .number(0.1), "y": .number(0.2), "width": .number(0.25), "height": .number(0.3)])
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([("blur", "rect", rect)])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Blur the left side")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.effectCards(for: turn).first)
        let right = ClipEffect.Rect(x: 0.6, y: 0.15, width: 0.2, height: 0.3)
        let left = try #require(card.effect?.rect)
        chat.beginEffectAdjustment(card, in: WorkspaceShell(app: editor.app), detectedFaces: [
            .init(label: "D2", kind: .face, start: card.start, end: card.end, rect: right),
            .init(label: "D1", kind: .face, start: card.start, end: card.end, rect: left)
        ])
        #expect(chat.effectFaces.map(\.label) == ["D1", "D2"])
        #expect(chat.adjustingEffectCard?.id == card.id)
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        func check(_ edit: () -> Void, result: (ClipEffect) -> Bool) throws {
            let before = try #require(editor.project.clipEffects.first)
            undo.removeAllActions()
            undo.beginUndoGrouping()
            edit()
            undo.endUndoGrouping()
            #expect(result(try #require(editor.project.clipEffects.first)))
            undo.undo()
            #expect(editor.project.clipEffects.first == before && !undo.canUndo)
            undo.redo()
        }
        try check({ chat.chooseEffectTarget("D2") }) { $0.rect == right && $0.tracking == .face }
        try check({ chat.chooseEffectTarget(nil) }) { $0.rect == right && $0.tracking == ClipEffect.Tracking.none }
        try check({ chat.moveEffectBox(horizontal: -0.02, vertical: 0) }) { abs(($0.rect?.x ?? 0) - 0.58) < 0.0001 }
        try check({ chat.nudgeEffectBoundary(start: true, steps: -1) }) { abs($0.start - (card.start - 0.1)) < 0.0001 }
        try check({ chat.nudgeEffectBoundary(start: false, steps: 1) }) { abs($0.end - (card.end + 0.1)) < 0.0001 }
        undo.beginUndoGrouping()
        chat.undoEffect(try #require(chat.adjustingEffectCard))
        undo.endUndoGrouping()
        #expect(editor.project.clipEffects.isEmpty)
    }

    @Test func overlayCardAppliesTextAndPlacementAndZoomCardOpensMotion() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("motionTitle", "text", .string("Copper lantern")), ("zoom", "scale", .number(1.2))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Overlay a title and zoom in")
        let turn = try #require(chat.turns.last)
        let cards = chat.effectCards(for: turn)
        let overlay = try #require(cards.first { $0.effect != nil })
        let zoom = try #require(cards.first { $0.motion != nil })
        let shell = WorkspaceShell(app: editor.app)
        chat.beginEffectAdjustment(overlay, in: shell)
        chat.applyEffectText("Glass lantern")
        chat.setEffectPlacement(.bottom)
        let adjusted = try #require(chat.effectCards(for: turn).first { $0.id == overlay.id })
        #expect(adjusted.effect?.text == "Glass lantern" && adjusted.effect?.position == .bottom)
        chat.editEffectZoom(zoom, in: shell)
        #expect(editor.motionCueEditing?.draft.original == zoom.motion)
        #expect(shell.panelJob(for: editor) == .motion)
    }

    @Test func emojiAndSoundCardsApplyTheirInlineChoices() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("emojiPop", "text", .string("⭐")), ("soundEffect", "query", .string("pop"))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Add a star and play a pop")
        let turn = try #require(chat.turns.last)
        let cards = chat.effectCards(for: turn)
        let emoji = try #require(cards.first { $0.title == "Emoji" })
        let sound = try #require(cards.first { $0.title == "Sound effect" })
        let shell = WorkspaceShell(app: editor.app)
        chat.beginEffectAdjustment(emoji, in: shell)
        chat.setEffectEmojiSize(1.25)
        #expect(chat.adjustingEffectCard?.effect?.scale == 1.25)
        chat.beginEffectAdjustment(sound, in: shell)
        chat.chooseBundledEffectSound("ding")
        let updated = try #require(chat.adjustingEffectCard?.effect)
        #expect(updated.sound?.id == "ding")
        #expect(abs(updated.end - updated.start - 0.8) < 0.0001)
    }

    @Test func externallyEditedEffectCardIsChanged() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("motionTitle", "text", .string("Copper lantern"))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Add a title")
        let turn = try #require(chat.turns.last)
        let proposed = try #require(chat.effectCards(for: turn).first)
        let shell = WorkspaceShell(app: editor.app)
        chat.beginEffectAdjustment(proposed, in: shell)
        #expect(chat.adjustingEffectCard?.id == proposed.id)
        var edited = try #require(editor.project.clipEffects.first)
        edited.text = "Silver lantern"
        editor.replace(try ClipEffects.adding([edited], to: editor.project), name: "Edit text by hand")
        let stale = try #require(chat.effectCards(for: turn).first)
        #expect(stale.state == .changed)
        #expect(stale.effect?.text == "Copper lantern")
        #expect(stale.actionReason != nil)
        #expect(chat.adjustingEffectCard == nil)
        #expect(chat.effectAdjustmentReason(stale) != nil)
        #expect(AgentEffectCard.actionable(proposed, in: editor.project) == nil)
        #expect(throws: AgentTurns.Refusal.unknownChange) { _ = try AgentTurns.keepEffect(proposed, in: editor.project) }
        #expect(throws: AgentTurns.Refusal.unknownChange) { _ = try AgentTurns.undoEffects([proposed], in: editor.project) }
        #expect(throws: AgentTurns.Refusal.unknownChange) { _ = try AgentTurns.updatingEffect(edited, for: proposed, in: editor.project) }
    }

    @Test func externallyRemovedEffectCardIsNotUndone() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("motionTitle", "text", .string("Copper lantern")), ("zoom", "scale", .number(1.2))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Add a title and zoom")
        let turn = try #require(chat.turns.last)
        let cards = chat.effectCards(for: turn)
        let title = try #require(cards.first { $0.effect != nil })
        let zoom = try #require(cards.first { $0.motion != nil })
        var next = try ClipEffects.removing([try #require(title.effect?.id)], from: editor.project)
        next = try ContextDemoProject.settingMotionCues([], in: next)
        editor.replace(next, name: "Remove effects by hand")
        let staleTitle = try #require(chat.effectCards(for: turn).first { $0.id == title.id })
        let staleZoom = try #require(chat.effectCards(for: turn).first { $0.id == zoom.id })
        #expect(staleTitle.state == .removed && staleZoom.state == .removed)
        #expect(AgentEffectCard.actionable(title, in: editor.project) == nil)
        #expect(AgentEffectCard.actionable(zoom, in: editor.project) == nil)
        #expect(throws: AgentTurns.Refusal.unknownChange) { _ = try AgentTurns.keepEffect(title, in: editor.project) }
        #expect(throws: AgentTurns.Refusal.unknownChange) { _ = try AgentTurns.undoEffects([title], in: editor.project) }
        let shell = WorkspaceShell(app: editor.app)
        chat.editEffectZoom(staleZoom, in: shell)
        #expect(shell.panelJob(for: editor) != .motion)
    }

    @Test func effectCardActionsKeepAndUndoOnlyTheirOwnEffect() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("motionTitle", "text", .string("Copper lantern")), ("zoom", "scale", .number(1.2))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Overlay a title and zoom in")
        let turn = try #require(chat.turns.last)
        let cards = chat.effectCards(for: turn)
        let title = try #require(cards.first { $0.effect != nil })
        let zoom = try #require(cards.first { $0.motion != nil })
        chat.playEffect(title, in: WorkspaceShell(app: editor.app))
        try #require(await TestDeadline.until { editor.previewStop != nil })
        let timeline = try #require(editor.renderTimeline)
        let stop = try #require(editor.previewStop)
        #expect(stop > timeline.mapTime(title.end) && stop < timeline.duration)
        chat.keepEffect(title)
        #expect(chat.effectCards(for: turn).first { $0.id == title.id }?.state == .kept)
        #expect(chat.effectCards(for: turn).first { $0.id == zoom.id }?.state == .preview)
        chat.undoEffect(title)
        #expect(chat.effectCards(for: turn).first { $0.id == title.id }?.state == .undone)
        #expect(chat.effectCards(for: turn).first { $0.id == zoom.id }?.state == .preview)
        #expect(editor.project.clipEffects.isEmpty && editor.project.motionCues.count == 1)
    }

    @Test func undoAllEffectCardsSupportsImmediateEditRedo() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([
            ("motionTitle", "text", .string("Copper lantern")), ("zoom", "scale", .number(1.2))
        ])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Overlay a title and zoom in")
        let turn = try #require(chat.turns.last)
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        undo.beginUndoGrouping()
        chat.undoAllEffects(in: turn)
        undo.endUndoGrouping()
        #expect(chat.effectCards(for: turn).allSatisfy { $0.state == .undone })
        #expect(editor.project.clipEffects.isEmpty && editor.project.motionCues.isEmpty)
        #expect(chat.canRedoEffectUndo)
        undo.beginUndoGrouping()
        chat.redoEffectUndo()
        undo.endUndoGrouping()
        #expect(editor.project.clipEffects.count == 1 && editor.project.motionCues.count == 1)
        #expect(!chat.canRedoEffectUndo)
        undo.undo()
        #expect(editor.project.clipEffects.isEmpty && editor.project.motionCues.isEmpty)
    }

    @Test func effectRedoIsTurnScopedClearsAdjustmentAndScaleUsesPlayheadTrack() async throws {
        let rect: JSONValue = .object(["x": .number(0.1), "y": .number(0.2), "width": .number(0.2), "height": .number(0.2)])
        let editor = try open(ScriptedConnector(replies: [reply([effectProposal([("blur", "rect", rect)])])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Blur the screen")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.effectCards(for: turn).first)
        let shell = WorkspaceShell(app: editor.app)
        chat.beginEffectAdjustment(card, in: shell, detectedFaces: [
            .init(label: "D1", kind: .face, start: card.start, end: card.end, rect: .init(x: 0.6, y: 0.2, width: 0.2, height: 0.2))
        ])
        #expect(!chat.hasRetargetedEffect(card))
        chat.chooseEffectTarget("D1")
        #expect(chat.hasRetargetedEffect(card))
        // Add a tracked sample at a different position and verify scaling uses the playhead sample rather than frame 0.
        var tracked = try #require(editor.project.clipEffects.first)
        let sampleRect = ClipEffect.Rect(x: 0.2, y: 0.5, width: 0.2, height: 0.2)
        tracked.track = [.init(t: card.start, rect: sampleRect)]
        let updated = try AgentTurns.updatingEffect(tracked, for: try #require(chat.adjustingEffectCard), in: editor.project)
        editor.replace(updated, name: "Seed track", fromAgentChat: true)
        editor.sourceTime = card.start
        chat.scaleEffectBox(factor: 1.1)
        let scaled = try #require(editor.project.clipEffects.first)
        #expect(abs((scaled.rect?.midX ?? 0) - sampleRect.midX) < 0.001)
        #expect(abs((scaled.rect?.midY ?? 0) - sampleRect.midY) < 0.001)
        #expect(scaled.tracking == ClipEffect.Tracking.none && (scaled.track ?? []).isEmpty)

        // Undoing the adjusted card clears adjustment and scopes Edit > Redo strictly to that turn.
        let beforeUndoRevision = editor.projectRevision
        chat.undoEffect(try #require(chat.adjustingEffectCard))
        #expect(editor.projectRevision > beforeUndoRevision, "ClipEffect-only Undo must bump projectRevision so SwiftUI redraws")
        #expect(chat.adjustingEffectCard == nil)
        #expect(chat.canRedoEffectUndo(for: turn.id))
        #expect(!chat.canRedoEffectUndo(for: "other-turn"))
        // Switching tabs must not invalidate Edit > Redo.
        let originalScope = editor.project.edits.activeClipId
        _ = editor.setScope(originalScope == nil ? editor.project.edits.clips.first?.id : nil)
        #expect(chat.canRedoEffectUndo(for: turn.id))
        _ = editor.setScope(originalScope)
        let beforeRedoRevision = editor.projectRevision
        chat.redoEffectUndo()
        #expect(editor.projectRevision > beforeRedoRevision, "ClipEffect-only Redo must bump projectRevision so SwiftUI redraws")
        #expect(chat.adjustingEffectCard == nil)
        #expect(!chat.canRedoEffectUndo(for: turn.id))
    }

    @Test func chatTurnWithTimeRangeContextSavesAndRoundTripsThroughProjectJSON() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([])]), syntheticWords: true)
        defer { editor.close() }
        let clip = try #require(editor.activeClip ?? editor.project.edits.clips.first)
        #expect(editor.setScope(clip.id))
        let first = try #require(editor.words.first { $0.id == clip.startWordId })
        let last = try #require(editor.words.first { $0.id == clip.endWordId })
        let start = first.start, end = last.end
        editor.askClaudeTimeRange = start...end
        editor.openAskClaudeOnTimeRange()
        let aim = editor.agentChat.currentAim
        #expect(aim.kind == .range)
        await editor.agentChat.send("Blur this moment")
        let encoded = try ProjectJSON.encode(editor.project)
        let reopened = try ProjectJSON.decode(encoded)
        #expect(reopened.agentThread?.turns.last?.request.aim == aim)
        #expect(editor.agentChat.currentAim == aim)
    }

    @Test func clipCardsFollowProposedClipsInThreadOrder() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("First", word: 14), proposal("Second", word: 9)])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        let cards = chat.clipCards(for: turn)
        #expect(cards.map(\.title) == ["Clip 3 · First", "Clip 2 · Second"])
        let first = try #require(cards.first)
        #expect(first.meta.contains("2 parts"))
        #expect(first.outline.count == 2 && first.outline[0].hasPrefix("Part 1 · "))
        #expect(first.verdict == "Not checked")
        #expect(first.spokenLabel.contains("First"))
        let checks: [(ClipListenThroughVerdict, String)] = [
            (.init(holdsTogether: true, reason: nil), "Holds together ✓"),
            (.init(holdsTogether: false, reason: "The lantern needs an introduction."), "Doesn’t hold together: The lantern needs an introduction."),
            (.init(notChecked: .unavailable), "Check unavailable"),
            (.init(notChecked: .metered), "Not checked: the connector is billed per request")
        ]
        let index = try #require(editor.project.edits.clips.firstIndex { $0.id == first.id })
        for (verdict, label) in checks {
            var next = editor.project
            next.edits.clips[index].listenThrough = verdict
            editor.replace(next, name: "Listen-through")
            let updated = try #require(chat.clipCards(for: turn).first)
            #expect(updated.id == first.id && updated.verdict == label)
            if verdict.hasProblems { #expect(updated.meta.hasSuffix("Not holding together")) }
        }
        var parts = try #require(editor.project.edits.clips[index].parts)
        parts[0].startWordId = editor.words[16].id
        parts[0].endWordId = editor.words[16].id
        #expect(editor.apply([.setClipParts(id: first.id, parts: parts)], name: "Trim the clip"))
        #expect(chat.clipCards(for: turn).first?.verdict == "Not checked")
        #expect(editor.apply([.setClipSelected(id: first.id, selected: false)], name: "Set up a pending clip"))
        let pending = try #require(chat.clipCards(for: turn).first)
        #expect(pending.meta.hasSuffix("Pending"))
        chat.keepClip(pending)
        let kept = try #require(chat.clipCards(for: turn).first)
        #expect(kept.meta.hasSuffix("Kept"))
        let target = ExportTarget.clip(first.id)
        let exported = editor.project
        try editor.app.exportLedger.record(.init(projectID: exported.id, targetID: first.id, exportedAt: Date(),
            planFingerprint: ExportFingerprint.value(exported, target: target), styleId: exported.captions.styleId,
            aspect: exported.export.aspect, outputPath: "/tmp/synthetic-clip.mp4", planFingerprintVersion: ExportFingerprint.version(for: exported)))
        #expect(chat.clipCards(for: turn).first?.meta.hasSuffix("Exported") == true)
        chat.askAboutClip(first.id)
        #expect(chat.attachments.contains { $0.clipId == first.id })
        let undo = UndoManager()
        editor.undoManager = undo
        chat.undoClip(kept)
        let removed = try #require(chat.clipCards(for: turn).first)
        #expect(removed.id == first.id)
        #expect(removed.title == "First")
        #expect(removed.spokenLabel == "First, removed")
        #expect(removed.actionReason == "This clip was removed.")
        let snapshot = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let reopened = EditorModel(document: VoxClipDocument(project: snapshot, demo: true), app: editor.app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        let restoredTurn = try #require(reopened.agentChat.turns.last)
        #expect(reopened.agentChat.clipCards(for: restoredTurn).first?.actionReason == removed.actionReason)
        undo.undo()
        let restored = try #require(chat.clipCards(for: turn).first)
        #expect(restored.id == first.id && restored.actionReason == nil && restored.meta.hasSuffix("Exported"))
    }

    @Test func runningTurnBlocksKeepFromCardAndStrip() async throws {
        let (entered, observe) = AsyncStream<Void>.makeStream()
        let (release, allow) = AsyncStream<Void>.makeStream()
        let first = reply([proposal("Copper", word: 14)])
        let done = reply([])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: first, model: model, stop: .complete) },
            { _, model in
                observe.yield(); observe.finish()
                for await _ in release { break }
                return RawCompletion(object: done, model: model, stop: .complete)
            }
        ])
        let editor = try open(connector, syntheticWords: true)
        defer { editor.close(); allow.finish() }
        // A Find Clips suggestion outside the chat proposal: Rewrite and Export keep it first, so the running turn must not block it.
        var next = editor.project
        next.edits.clips.append(ClipRange(id: "found", startWordId: editor.words[1].id, endWordId: editor.words[3].id,
                                          title: "Found", origin: .ai, selected: false))
        #expect(editor.replace(next, name: "Find clips") != nil)
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.clipCards(for: turn).first)
        let run = Task { defer { observe.finish() }; await chat.send("Tell me about this clip") }
        for await _ in entered { break }
        #expect(chat.isRunning)

        let reason = "Stop the running turn to change this proposal."
        #expect(chat.clipCards(for: turn).first?.keepReason == reason)
        #expect(editor.workspaceClipKeepReason(card.id) == reason)
        chat.keepClip(card)
        editor.keep(card.id)
        #expect(editor.workspaceClipIsPending(card.id))
        #expect(editor.workspaceClipKeepReason("found") == nil)
        editor.keep("found")
        #expect(!editor.workspaceClipIsPending("found"))

        allow.finish()
        await run.value
        #expect(editor.workspaceClipKeepReason(card.id) == nil)
        #expect(chat.clipCards(for: turn).first?.keepReason == nil)
        chat.keepClip(card)
        #expect(!editor.workspaceClipIsPending(card.id))
    }

    @Test(arguments: [false, true]) func keepingOneCardLeavesItsSiblingPending(revised: Bool) async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Copper", word: 14), proposal("Lantern", word: 9)])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        #expect(turn.isPending)
        if revised {
            let grouped = try AgentTurns.revise(editor.project, proposed: editor.project, turnId: turn.id,
                                                revisionId: "revision", changeId: "grouped", label: "Two clips", undoName: "Revise clips")
            _ = editor.replace(grouped, name: "Revise clips", fromAgentChat: true)
            #expect(chat.turns.last?.changes.count == 1)
        }
        let cards = chat.clipCards(for: turn)
        try #require(cards.count == 2)
        #expect(cards.allSatisfy { $0.keepReason == nil && $0.meta.hasSuffix("Pending") })
        let undo = UndoManager()
        editor.undoManager = undo

        chat.keepClip(cards[0])

        let updated = chat.clipCards(for: turn)
        #expect(updated[0].meta.hasSuffix("Kept") && updated[0].keepReason != nil)
        #expect(updated[1].meta.hasSuffix("Pending") && updated[1].keepReason == nil)
        #expect(chat.proposalBar?.changeCount == 1)
        undo.undo()
        #expect(chat.clipCards(for: turn).map(\.meta) == cards.map(\.meta))
        #expect(chat.clipCards(for: turn).allSatisfy { $0.keepReason == nil })
        undo.redo()
        let snapshot = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let reopened = EditorModel(document: VoxClipDocument(project: snapshot, demo: true), app: editor.app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        let restored = reopened.agentChat.clipCards(for: try #require(reopened.agentChat.turns.last))
        #expect(restored.map { $0.meta.hasSuffix("Kept") } == [true, false])

        reopened.agentChat.undoProposal()

        #expect(reopened.project.edits.clips.contains { $0.id == cards[0].id })
        #expect(!reopened.project.edits.clips.contains { $0.id == cards[1].id })
        #expect(reopened.agentChat.proposalBar == nil)
    }

    @Test func clipStripAndCardAgreeOnPendingAndKeep() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Lantern story", word: 14)])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a lantern clip")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.clipCards(for: turn).first)
        let clip = try #require(editor.project.edits.clips.first { $0.id == card.id })
        #expect(card.meta.hasSuffix("Pending"))
        #expect(editor.workspaceClipState(clip.id) == .pending)
        #expect(editor.workspaceClipSpokenLabel(clip, suggested: false, strip: true, number: 1, duration: 1).contains("Pending"))
        let undo = UndoManager()
        editor.undoManager = undo

        editor.keep(clip.id)

        #expect(editor.workspaceClipState(clip.id) == .kept)
        #expect(chat.clipCards(for: turn).first?.meta.hasSuffix("Kept") == true)
        #expect(chat.proposalBar == nil)
        undo.undo()
        #expect(editor.workspaceClipState(clip.id) == .pending)
        #expect(chat.clipCards(for: turn).first?.keepReason == nil)
    }

    @Test func playingClipCardReplacesBeforeWithTheEditedCut() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Lantern story", word: 14)])]), syntheticWords: true)
        defer { editor.close() }
        #expect(editor.setScope(nil))
        await editor.start()
        try #require(await TestDeadline.until { editor.preview.installedTimeline != nil })
        let before = try #require(editor.preview.installedTimeline)
        let chat = editor.agentChat
        await chat.send("Make a lantern clip")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.clipCards(for: turn).first)
        #expect(editor.setScope(card.id))
        let edited = try #require(editor.renderTimeline)
        #expect(edited != before)
        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == before })

        chat.playClip(card)

        #expect(await TestDeadline.until { editor.preview.isPlaying && editor.preview.installedTimeline == edited })
        #expect(editor.activeClip?.id == card.id)
        #expect(editor.agentPreviewMode == .proposed)
    }

    #if DEBUG
    @Test func playingClipCardRevealsViewerHiddenBesideTranscript() async throws {
        let seed = try open(ScriptedConnector(replies: [reply([proposal("Lantern story", word: 14)])]), syntheticWords: true)
        defer { seed.close() }
        let shell = WorkspaceShell(app: seed.app)
        shell.windowWidth = 1440
        await shell.attachForTesting(seed.document, selection: .fullTake, preview: DemoPreviewEngine())
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a lantern clip")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.clipCards(for: turn).first)
        if !shell.viewerShown { shell.toggleViewer() }
        shell.toggleViewerPane()
        try #require(shell.viewerShown && !shell.viewerPaneShown)

        chat.playClip(card, in: shell)

        #expect(shell.viewerPaneShown)
        #expect(await TestDeadline.until { editor.preview.isPlaying })
    }
    #endif

    @Test func findClipsRecordsAContinuousClipWithoutSendingChat() throws {
        let editor = try open(syntheticWords: true)
        defer { editor.close() }
        var next = editor.project
        let clip = ClipRange(id: "lantern-proposal", startWordId: editor.words[13].id, endWordId: editor.words[15].id,
                             title: "Lantern keeper", origin: .ai, selected: false)
        next.edits.clips.append(clip)
        #expect(editor.replace(next, name: "Find clips") != nil)
        let chat = editor.agentChat
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.clipCards(for: turn).first)
        #expect(turn.request.text == "Find Clips")
        #expect(card.id == clip.id && card.outline.isEmpty)
        #expect(card.meta.hasSuffix("1 continuous part · Pending"))
    }

    @Test func proposalBarStepsThroughChangesAndKeepsTheTurn() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("First", word: 14), proposal("Second", word: 9)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        let first = try #require(chat.clip(for: turn.changes[0]))
        let second = try #require(chat.clip(for: turn.changes[1]))
        #expect(chat.proposalBar?.countLabel == "Change 1 of 2")

        chat.stepProposal(1)
        #expect(chat.proposalBar?.countLabel == "Change 2 of 2")
        #expect(editor.activeClip?.id == second.id)
        #expect(editor.timelineItemSelection == [.part(try #require(second.parts?.first?.id))])
        #expect(chat.proposalFocus?.item == editor.timelineItemSelection.first)

        chat.stepProposal(-1)
        #expect(editor.activeClip?.id == first.id)
        #expect(chat.proposalBar?.countLabel == "Change 1 of 2")
        chat.keepProposal()
        #expect(chat.turns.last?.state == .kept)
        #expect(chat.proposalBar == nil)
    }

    @Test func proposalBarStepsAcrossPendingTurnsButUndoesNewest() async throws {
        let editor = try open(ScriptedConnector(replies: [
            reply([proposal("First", word: 14)]), reply([proposal("Second", word: 9)])
        ]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make the first clip")
        await chat.send("Make a separate second clip")
        let pending = chat.turns.filter(\.isPending)
        #expect(pending.map { $0.changes.count } == [1, 1])
        let older = try #require(pending.first)
        let newer = try #require(pending.last)
        #expect(chat.proposalBar?.countLabel == "Change 2 of 2")
        #expect(chat.proposalBar?.previousReason == nil)
        chat.stepProposal(-1)
        #expect(chat.proposalBar?.countLabel == "Change 1 of 2")
        #expect(chat.proposalCursor?.turnID == older.id)
        #expect(chat.proposalBar?.nextReason == nil)
        chat.stepProposal(1)
        #expect(chat.proposalCursor?.turnID == newer.id)
        chat.stepProposal(-1)
        chat.undoProposal()
        #expect(chat.turns.filter(\.isPending).map(\.id) == [older.id])
    }

    @Test func proposalBarUndoDropsThePendingTurn() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let clips = editor.project.edits.clips
        await editor.agentChat.send("Make a clip")
        editor.agentChat.undoProposal()
        #expect(editor.project.edits.clips == clips)
        #expect(editor.agentChat.turns.last?.state == .undone)
        #expect(editor.agentChat.proposalBar == nil)
    }

    @Test func trimToPlayheadMapsBeforePlaybackToTheProposedWord() async throws {
        let makeStory = call("propose_timeline", [
            "newClip": .object(["kind": .string("story"), "title": .string("Reordered")]),
            "parts": .array([(18, 21), (8, 11)].map { start, end in
                .object(["startWord": .number(Double(start)), "endWord": .number(Double(end))])
            }),
            "reason": .string("Lead with the second passage.")
        ])
        let editor = try open(ScriptedConnector(replies: [reply([makeStory])]))
        defer { editor.close() }
        #expect(editor.setScope(nil))
        await editor.start()
        try #require(await TestDeadline.until { editor.preview.installedTimeline != nil })
        let before = try #require(editor.preview.installedTimeline)
        await editor.agentChat.send("Reorder the two passages")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Reordered" })
        let part = try #require(clip.parts?.first)
        let wordIndex = try #require(editor.index(part.startWordId)) + 1
        let target = editor.words[wordIndex]
        #expect(editor.setScope(clip.id))
        let proposed = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == proposed })
        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == before })
        let source = target.start + 0.02
        let beforeTime = before.mapTime(source)
        let proposedTime = proposed.mapTime(source)
        try #require(abs(beforeTime - proposedTime) > 0.1)
        try await editor.preview.seek(to: beforeTime, exact: true)
        for _ in 0..<20 where abs(editor.sourceTime - source) > 0.001 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(abs(editor.sourceTime - source) < 0.001)
        #expect(abs(editor.viewerPlaybackPosition.time - beforeTime) < 0.001)
        #expect(editor.viewerPlaybackPosition.duration == before.duration)
        #expect(abs(editor.timelinePlayhead(on: .edited) - proposedTime) < 0.001)
        editor.trimTimelineItemToPlayhead(.part(part.id), edge: .start)
        #expect(editor.activeClip?.parts?.first?.startWordId == target.id)
    }

    @Test(arguments: [true, false]) func previewPlaysBeforeTheOldestPendingTurnAndResetsOnResolution(_ keep: Bool) async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("First", word: 14)]), reply([proposal("Second", word: 9)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        let baseline = try #require(editor.renderTimeline)
        await chat.send("Make a clip")
        await chat.send("Make a second clip too")
        #expect(chat.pendingCount == 2)
        let clip = try #require(chat.turns.last?.changes.first.flatMap(chat.clip(for:)))
        editor.activate(clip)
        let proposed = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == proposed })
        #expect(baseline != proposed)
        let project = editor.project

        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == baseline })
        #expect(editor.agentPreviewMode == .before)
        #expect(editor.project == project)
        editor.setAgentPreviewMode(.proposed)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == proposed })
        #expect(editor.project == project)

        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == baseline })
        if keep { chat.keepProposal() } else { chat.undoProposal() }
        let resolved = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == resolved })
        #expect(editor.agentPreviewMode == .proposed)
        #expect(chat.pendingCount == (keep ? 0 : 1))
    }

    @Test func changePlaybackStartsBeforeTheAffectedTime() async throws {
        let editor = try open()
        defer { editor.close() }
        let clip = try #require(editor.activeClip)
        let effect = ClipEffect(id: "late-title", clipId: clip.id, kind: .title, start: 8.6, end: 9, text: "Late title", position: .center)
        var proposed = editor.project
        proposed.clipEffects.append(effect)
        let change = try #require(try AgentTurns.change(from: editor.project, to: proposed, id: effect.id,
                                                        label: "Late title", undoName: "Add title"))
        editor.replace(proposed, name: "Chat proposal", fromAgentChat: true)
        let timeline = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until { editor.preview.installedTimeline == timeline })
        let expected = timeline.mapTime(effect.start) - 1.25
        try #require(expected > 0.5)

        editor.agentChat.play(change, in: WorkspaceShell(app: editor.app))
        let deadline = ContinuousClock.now + .seconds(1)
        while !editor.isPlaying && ContinuousClock.now < deadline { await Task.yield() }
        #expect(editor.isPlaying)
        #expect(abs(editor.preview.editedTime - expected) < 0.1)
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
        #expect(chat.redoReason(turn.id, change: change.id) == nil)
        chat.redo(turn.id, change: change.id)
        #expect(editor.project.edits.clips.count == before + 2)
    }

    @Test(arguments: [false, true]) func redoShowsWhyTheChangeCannotBeReapplied(_ pruned: Bool) async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let turn = try #require(chat.turns.last)
        let change = try #require(turn.changes.first)
        var clip = try #require(chat.clip(for: change))
        chat.undo(turn.id, change: change.id)
        var project = editor.project
        if pruned {
            let turnIndex = try #require(project.agentThread?.turns.firstIndex { $0.id == turn.id })
            project.agentThread?.turns[turnIndex].changes[0].patch = []
        } else {
            clip.title = "Hand edit"
            project.edits.clips.append(clip)
        }
        editor.replace(project, name: pruned ? "Prune checkpoint" : "Restore clip", fromAgentChat: pruned)

        let expected = pruned ? AgentTurns.prunedReason : "You changed this since undoing it. Redo would replace your change."
        #expect(chat.redoReason(turn.id, change: change.id) == expected)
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

    @Test func freshProposeThreadQuotesPaidOffersAgainstTheDefaultCap() async throws {
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("generateMusic"), "target": .string("clip-2f1c"), "brief": .string("Quiet piano")])])])
        let editor = try open(connector)
        defer { editor.close() }
        #expect(editor.agentChat.mode == .propose)
        #expect(editor.app.settings.values[ClipsMode.capKey] == nil)
        #expect(editor.agentChat.spendCap == 2)
        #expect(editor.agentChat.capLeft == 2)
        let candidate = MusicCandidate(id: "quote", source: .generated, title: "Quiet piano", license: .generated,
            fileExtension: "wav", prompt: "Quiet piano", durationSeconds: 30,
            estimate: .init(provider: "elevenlabs", operation: "musicCompose", units: 30, unit: "second", usd: 0.01, basis: "fixture"))
        editor.musicPanel.services = .init(suggest: { _, _ in .init(candidates: []) }, fetch: { _ in
            Issue.record("An offer must not fetch or generate audio on its own."); return Data()
        }, folder: { nil }, price: { _, _ in .init(candidates: [candidate]) })
        await editor.agentChat.send("Offer music")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        #if DEBUG
        #expect(editor.announcements.filter { $0.hasPrefix("Claude offered ") && $0.contains(offer.quoteUSD) && $0.contains("left") }.count == 1)
        #endif
        #expect(editor.musicPanel.generationChoice(model: editor) == nil)
        #expect(editor.project.music.isEmpty)
        editor.agentChat.openOffer(offer)
        await editor.musicPanel.settled()
        #expect(editor.app.shell.panelJob(for: editor) == .music)
        #expect(editor.musicPanel.prompt == "Quiet piano")
        #expect(editor.musicPanel.generationChoice(model: editor) == candidate)
        #expect(editor.project.music.isEmpty)
    }

    @Test func chatMusicCountsAcceptedAudioThatCannotBeImported() async throws {
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("generateMusic"), "target": .string("clip-2f1c"), "brief": .string("Quiet piano")])])])
        let editor = try open(connector)
        defer { editor.close() }
        let candidate = MusicCandidate(id: "quote", source: .generated, title: "Quiet piano", license: .generated,
            fileExtension: "wav", prompt: "Quiet piano", durationSeconds: 30,
            estimate: .init(provider: "elevenlabs", operation: "musicCompose", units: 30, unit: "second", usd: 0.01, basis: "fixture"))
        editor.musicPanel.services = .init(suggest: { _, _ in .init(candidates: []) }, fetch: { _ in throw CancellationError() },
            folder: { nil }, generate: { _, accepted in
                await accepted()
                await accepted()
                return Data()
            }, price: { _, _ in .init(candidates: [candidate]) })
        await editor.agentChat.send("Offer music")
        editor.agentChat.openOffer(try #require(editor.agentChat.turns.last?.offers.first))
        await editor.musicPanel.settled()
        editor.musicPanel.use(candidate, model: editor)
        await editor.musicPanel.settled()
        #expect(editor.project.music.isEmpty)
        #expect(editor.agentChat.turns.last?.offers.first?.assetId == nil)
        #expect(editor.agentChat.capLeft == Decimal(string: "1.99"))
    }

    @Test func acceptingDefaultKitRecordsItsSnapshotInOneUndo() throws {
        let editor = try open(syntheticWords: true)
        defer { editor.close() }
        let library = try editor.app.openStyleKitLibrary()
        let style = try #require(editor.cardClipStyle)
        var kit = StyleKit(id: "weekend", name: "Weekend", clipStyle: style)
        try library.save(kit)
        try library.setDefault(id: kit.id)
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        undo.beginUndoGrouping()
        editor.collapseClipStyleCard()
        undo.endUndoGrouping()
        #expect(editor.project.styleKit == kit)
        kit.name = "Weekend notes"
        let latest = try library.update(kit)
        #expect(editor.latestStyleKit == latest)
        undo.undo()
        #expect(editor.project.styleKit == nil && editor.project.clipStyle == nil)
    }

    @Test func styleKitCaptionUpdatesAndUndoFollowTheSharedVector() throws {
        struct Vector: Decodable {
            let before: String
            let after: String
            let beforePin: String?
            let afterPin: String?
        }
        let fixture = try SharedResources.locate().root.appending(path: "fixtures/agent-chat/style-kit-caption-updates.json")
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: fixture))
        for vector in vectors {
            let editor = try open(syntheticWords: true)
            defer { editor.close() }
            let clipID = try #require(editor.project.edits.activeClipId)
            let library = try editor.app.openStyleKitLibrary()
            var style = try #require(editor.cardClipStyle)
            style.captions = ClipCaptionChoice(raw: vector.before)
            let kit = StyleKit(id: "workshop", name: "Workshop", clipStyle: style)
            try library.save(kit)
            editor.replace(try kit.applying(to: editor.project, captionStyles: []), name: "Apply style kit")
            #expect(editor.project.clipStyle?.captionPicks[clipID]?.styleId == vector.beforePin)
            var edited = kit
            edited.clipStyle.captions = ClipCaptionChoice(raw: vector.after)
            let latest = try library.update(edited)
            let undo = UndoManager()
            undo.groupsByEvent = false
            editor.undoManager = undo
            undo.beginUndoGrouping()
            editor.updateToLatestStyleKit()
            undo.endUndoGrouping()
            #expect(editor.project.styleKit == latest)
            #expect(editor.project.clipStyle?.captionPicks[clipID]?.styleId == vector.afterPin)
            undo.undo()
            #expect(editor.project.styleKit == kit)
            #expect(editor.project.clipStyle?.captionPicks[clipID]?.styleId == vector.beforePin)
        }
    }

    @Test func styleKitPickerAndUpdateUseTheSavedVersion() throws {
        let editor = try open(syntheticWords: true)
        defer { editor.close() }
        let library = try editor.app.openStyleKitLibrary()
        let migrated = try library.kit(id: StyleKit.migrationID)
        let kit = try #require(migrated)
        let chat = editor.agentChat
        chat.draft = "Edit @my"
        #expect(chat.styleKitMatches("my").map(\.id) == [kit.id])
        chat.pickStyleKit(kit)
        #expect(chat.chosenStyleKit?.id == kit.id && chat.draft == "Edit ")
        chat.removeStyleKit()
        #expect(chat.chosenStyleKit == nil)
        editor.replace(try kit.applying(to: editor.project, captionStyles: []), name: "Apply style kit")
        #expect(editor.latestStyleKit == nil)
        var renamed = kit
        renamed.name = "Studio notes"
        renamed.clipStyle.captions = .off
        renamed.look = "softSkin"
        renamed.titleTemplateId = "title"
        let latest = try library.update(renamed)
        #expect(editor.latestStyleKit?.version == latest.version && editor.project.styleKit?.name == kit.name)
        let before = editor.project
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        undo.beginUndoGrouping()
        editor.updateToLatestStyleKit()
        undo.endUndoGrouping()
        #expect(editor.project.styleKit?.name == latest.name)
        #expect(editor.clipStyleState.kitNotice == "Updated captions and look. New title template applies to the next title.")
        #expect(editor.project.captionSettings(forClip: editor.project.edits.activeClipId).styleId == "off")
        #expect(ClipControlsProject.controls(for: editor.project.edits.activeClipId, in: editor.project)?.colorGrade?.preset == "softSkin")
        #expect(editor.project.clipEffects == before.clipEffects)
        undo.undo()
        #expect(editor.project.styleKit?.name == kit.name)
        #expect(editor.project.clipControls == before.clipControls && editor.project.clipStyle == before.clipStyle)
    }

    @Test func styleKitLookUpdateWaitsForAnActiveClip() throws {
        let editor = try open(syntheticWords: true)
        defer { editor.close() }
        let library = try editor.app.openStyleKitLibrary()
        let migrated = try library.kit(id: StyleKit.migrationID)
        let kit = try #require(migrated)
        editor.replace(try kit.applying(to: editor.project, captionStyles: []), name: "Apply style kit")
        let clipID = try #require(editor.project.edits.activeClipId)
        var changed = kit
        changed.look = "bw"
        let latest = try library.update(changed)
        #expect(editor.setScope(nil))
        #expect(editor.styleKitUpdateBlockReason(editor.latestStyleKit) == "Select a clip to update it")
        editor.updateToLatestStyleKit()
        #expect(editor.project.styleKit == kit)
        #expect(editor.latestStyleKit == latest)
        #expect(editor.setScope(clipID))
        editor.updateToLatestStyleKit()
        #expect(editor.project.styleKit == latest)
    }

    @Test func styleKitPickerMovesSelectsAndDismisses() throws {
        let editor = try open(syntheticWords: true)
        defer { editor.close() }
        let library = try editor.app.openStyleKitLibrary()
        let migrated = try library.kit(id: StyleKit.migrationID)
        var other = try #require(migrated)
        other.id = "weekend"
        other.name = "Weekend"
        _ = try library.importing(other.data())
        let chat = editor.agentChat
        chat.draft = "Edit @"
        let kits = chat.styleKitMatches("")
        #expect(kits.count == 2)
        chat.moveStyleKitHighlight(1)
        #expect(chat.highlightedStyleKit?.id == kits.last?.id)
        #expect(chat.styleKitAccessibilityName(other) == "Weekend, Not current, \(other.summary)")
        #if DEBUG
        #expect(editor.lastAnnouncement == chat.styleKitAccessibilityName(other))
        #endif
        chat.moveStyleKitHighlight(-1)
        #expect(chat.highlightedStyleKit?.id == kits.first?.id)
        let current = try #require(kits.first)
        #expect(chat.styleKitAccessibilityName(current) == "\(current.name), Current kit, \(current.summary)")
        #if DEBUG
        #expect(editor.lastAnnouncement == chat.styleKitAccessibilityName(current))
        #endif
        #if DEBUG
        let announcementCount = editor.announcements.count
        #endif
        chat.draft = "Edit @Week"
        #expect(chat.highlightedStyleKit?.id == other.id)
        #if DEBUG
        #expect(editor.lastAnnouncement == chat.styleKitAccessibilityName(other))
        #expect(editor.announcements.count == announcementCount + 1)
        #endif
        chat.draft = "Edit @Weeke"
        #if DEBUG
        #expect(editor.announcements.count == announcementCount + 1)
        #endif
        // The list appearing right after a draft edit doesn't read the kit twice; reopening it does read it.
        chat.styleKitListAppeared()
        #if DEBUG
        #expect(editor.announcements.count == announcementCount + 1)
        #endif
        chat.styleKitListDisappeared()
        chat.styleKitListAppeared()
        #if DEBUG
        #expect(editor.announcements.count == announcementCount + 2)
        #expect(editor.lastAnnouncement == chat.styleKitAccessibilityName(other))
        #endif
        #expect(chat.pickHighlightedStyleKit())
        #expect(chat.chosenStyleKit?.id == kits.last?.id && chat.draft == "Edit ")
        chat.draft = "Edit @"
        #expect(chat.dismissMentions())
        #expect(chat.mentionQuery == nil && chat.draft == "Edit @")
    }

    @Test func skillPickerFiltersPicksRemovesAndClosesInline() async throws {
        let editor = try open(ScriptedConnector(replies: []))
        defer { editor.close() }
        let chat = editor.agentChat
        chat.draft = "/"
        #expect(chat.skillPickerOpen)
        let first = chat.highlightedSkill?.name
        chat.moveSkillHighlight(1)
        #expect(chat.highlightedSkill?.name != first)
        chat.draft = "/stakes"
        #expect(chat.skillMatches.map(\.name) == ["hook"])
        chat.pickHighlightedSkill()
        #expect(chat.chosenSkill?.name == "hook")
        #expect(chat.draft.isEmpty && !chat.skillPickerOpen)
        chat.removeSkill()
        #expect(chat.chosenSkill == nil)
        chat.draft = "/"
        chat.dismissSkills()
        #expect(!chat.skillPickerOpen && chat.draft == "/")
    }

    @Test func slashDraftSendsUnchangedAfterDismissingSkillPicker() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        let text = "/usr/bin/ffmpeg appears in the transcript "
        chat.draft = text
        #expect(chat.skillPickerOpen)
        await chat.submitDraft()
        #expect(chat.turns.isEmpty)
        chat.dismissSkills()
        await chat.submitDraft()
        #expect(chat.turns.last?.request.text == text)
    }

    @Test func skillAndKitTagsFitInOneComposerRow() async throws {
        let editor = try open(ScriptedConnector(replies: []), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        chat.draft = "/stakes"
        chat.pickHighlightedSkill()
        try #require(chat.chosenSkill != nil)
        let library = try editor.app.openStyleKitLibrary()
        let stored = try library.kit(id: StyleKit.migrationID)
        let kit = try #require(stored)

        let skillOnly = await mountedComposerHeight(chat)
        chat.pickStyleKit(kit)
        let bothTags = await mountedComposerHeight(chat)
        chat.removeSkill()
        let kitOnly = await mountedComposerHeight(chat)
        #expect(bothTags <= max(skillOnly, kitOnly) + 1)
    }

    @Test func modeShortcutDoesNotReopenMenuOnComposerRemount() async throws {
        let editor = try open(ScriptedConnector(replies: []))
        defer { editor.close() }
        let chat = editor.agentChat

        let closedHeight = await mountedComposerHeight(chat)
        chat.toggleModeMenu()
        let openHeight = await mountedComposerHeight(chat)
        try #require(openHeight > closedHeight)
        #expect(await mountedComposerHeight(chat) == closedHeight)
    }

    private func mountedComposerHeight(_ chat: AgentChatViewModel) async -> CGFloat {
        let host = NSHostingView(rootView: AgentChatComposer(chat: chat).frame(width: 420))
        host.frame = CGRect(x: 0, y: 0, width: 420, height: 300)
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        return host.fittingSize.height
    }

    @Test func keyApprovalGatesSuggestionSendsWithTheComposerReason() async throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [])
        let editor = try open(connector)
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        let chat = editor.agentChat
        let chip = try #require(chat.chips.first { $0.reason == nil })
        await chat.send(chip.prompt)
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected key approval"); return }
        #expect(chat.disabledReason == "Approve this key for the thread to send.")
        #expect(chat.disabledReason == chat.draftReason)
        await chat.send(chip.prompt)
        #expect(await connector.requests.isEmpty)
        await chat.respond(approval, allow: false)
        #expect(chat.disabledReason == nil)
    }

    @Test func postableRunUsesTheCeilingShownInChat() async throws {
        let clipID = "clip-2f1c"
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("makeItPostable"), "target": .string(clipID)])])])
        let editor = try open(connector)
        defer { editor.close() }
        let remaining = Decimal(1) / 100
        let budget = MakeItBudget(cap: 2, fixed: true)
        budget.charge(2 - remaining)
        editor.claudeMode.budget = budget
        var services = MakeItServices.live
        services.plan = { _, _, _, _ in throw CancellationError() }
        let independent = try #require(editor.makeItCap(clipID: clipID))
        #expect(independent > remaining)
        await editor.agentChat.send("Offer to make this postable")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        #expect(Decimal(string: offer.quoteUSD) == remaining)
        editor.agentChat.openOffer(offer)
        editor.makeIt.services = services
        let run = try #require(editor.makeIt.active)
        #expect(run.cap == remaining)
        await run.task?.value
    }

    @Test func postablePurchaseRecordsTheAssetAndActualSpendInChat() async throws {
        let clipID = "clip-2f1c"
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("makeItPostable"), "target": .string(clipID)])])])
        let editor = try open(connector)
        defer { editor.close() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let pcm = try PCMFile(url: url, rate: 48_000, channels: 2, float: false)
        try pcm.append(Data(count: 48_000 * 4))
        try pcm.finish()
        let bytes = try Data(contentsOf: url)
        let candidate = MusicCandidate(id: "postable-music", source: .generated, title: "Calm piano", license: .generated,
            fileExtension: "wav", prompt: "Instrumental piano", durationSeconds: 1,
            estimate: .init(provider: "elevenlabs", operation: "musicCompose", units: 1, unit: "second", usd: 0.04, basis: "fixture"))
        editor.musicPanel.services = MusicPanelServices(suggest: { _, _ in .init(candidates: [candidate]) },
            fetch: { _ in bytes }, folder: { nil })
        editor.makeIt.services = MakeItServices(plan: { request, _, _, _ in
            guard case .clip(let range) = request.mode else { throw CancellationError() }
            let plan = ClipAutopilotPlan(startWord: range.lowerBound, endWord: range.upperBound, title: "Ready",
                hook: "Ready", captions: .init(styleId: "vox-bold", font: .init(family: "Roboto", weight: 900), textCase: .upper, wordsPerCaption: 3),
                music: [.init(title: "Calm piano", mood: "calm", prompt: "Instrumental piano", reason: "Quiet", underVoiceDb: 18)],
                musicPick: 0, postText: "Ready", score: 8, verdict: .post)
            return .init(plans: [plan])
        }, voice: { _, _ in .init(result: .unavailable("Not requested")) }, voiceAvailable: { _ in false })
        await editor.agentChat.send("Offer to make this postable")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        editor.agentChat.openOffer(offer)
        let run = try #require(editor.makeIt.active)
        await run.task?.value
        let asset = try #require(editor.project.music.first)
        let turn = try #require(editor.agentChat.turns.last)
        let bought = try #require(turn.offers.first)
        #expect(bought.state == .bought)
        #expect(bought.assetId == asset.id)
        #expect(editor.agentChat.offerReason(bought) != nil)
        #expect(editor.agentChat.capLeft == Decimal(string: "1.96"))
        #expect(turn.events.filter { $0.kind == .bought }.count == 1)
    }

    @Test func billedRewriteWithoutATakeCanRetryWithFreshCapApproval() async throws {
        let wordIDs = ["w12", "w13"]
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string("revoice"),
            "target": .string("clip-2f1c"), "words": .array(wordIDs.map(JSONValue.string)),
            "brief": .string("Sharper results")])])])
        let editor = try open(connector)
        defer { editor.close() }
        await editor.agentChat.send("Offer a different take")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        editor.agentChat.openOffer(offer)
        let rewrite = try #require(editor.openRewrite)
        let reserve = try #require(rewrite.reserveChatPurchase)
        let bill = try #require(rewrite.onChatPurchase)
        let budget = MakeItBudget(cap: 0.05)
        editor.claudeMode.budget = budget

        let first = try reserve(0.05)
        bill(nil, 0.02, first.capture(0.02))
        first.release()
        #expect(editor.agentChat.turns.last?.offers.first?.state == .offered)
        #expect(editor.agentChat.turns.last?.offers.first?.assetId == nil)
        #expect((try? reserve(0.04)) == nil)

        let retry = try reserve(0.03)
        bill("saved-take", 0.03, retry.capture(0.03))
        retry.release()
        #expect(editor.agentChat.turns.last?.offers.first?.state == .bought)
        #expect(editor.agentChat.turns.last?.offers.first?.assetId == "saved-take")
        #expect(editor.agentChat.turns.flatMap(\.events).compactMap(AgentChatViewModel.purchaseAmount) == [0.02, 0.03])
        #expect(budget.remaining == 0)
    }

    @Test(arguments: ["revoice", "lipSync"])
    func voiceOfferOpensASeededSelectionRewrite(kind: String) async throws {
        let wordIDs = ["w12", "w13"]
        let connector = ScriptedConnector(replies: [reply([call("offer", ["kind": .string(kind),
            "target": .string("clip-2f1c"), "words": .array(wordIDs.map(JSONValue.string)),
            "brief": .string("Sharper results")])])])
        let editor = try open(connector)
        defer { editor.close() }
        await editor.agentChat.send("Offer a different take")
        let offer = try #require(editor.agentChat.turns.last?.offers.first)
        editor.agentChat.openOffer(offer)
        let rewrite = try #require(editor.openRewrite)
        #expect(rewrite.source.map(\.id) == wordIDs)
        #expect(rewrite.changes.flatMap(\.hunk.newTokens) == ["Sharper", "results"])
        #expect(editor.app.shell.panelJob(for: editor) == .rewrite)
        #expect(await connector.requests.count == 1)
    }

    @Test func rewriteSummaryLinkRevealsWithoutStartingAnotherRewrite() throws {
        let editor = try open(ScriptedConnector(replies: []))
        defer { editor.close() }
        let lower = try #require(editor.index("w12"))
        let session = RewriteSession(editor: editor, scope: .selection(lower...lower), envelope: nil, connector: nil)
        editor.openRewrite = session
        try session.receivePassage("Sharper")
        session.showReplyInTranscript()
        session.showProposal()
        let proposal = try #require(editor.proposal?.id)
        let shell = editor.app.shell
        shell.choosePanelJob(.transcript, for: editor)
        editor.agentChat.follow(.init(panel: "rewrite", label: "Open Rewrite", target: "clip-2f1c"), in: shell)
        #expect(editor.rewriteOpenTask == nil)
        #expect(editor.openRewrite === session)
        #expect(editor.proposal?.id == proposal)
        #expect(shell.panelJob(for: editor) == .rewrite)
    }

    @Test func keyApprovalIsInlineAndScopedToThisThread() async throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        let chat = editor.agentChat
        await chat.send("First attempt")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }
        #expect(approval.estimatedUSD == (Decimal(2) / 100)...(Decimal(6) / 100))
        #expect(await connector.requests.isEmpty)
        await chat.respond(approval, allow: false)
        #expect(await connector.requests.isEmpty)
        await chat.send("First approved request")
        guard case .approvalRequired(let nextApproval) = chat.status else { Issue.record("Declining must not approve the key"); return }
        await chat.respond(nextApproval, allow: true)
        await chat.send("Second approved request")
        #expect(await connector.requests.count == 2)
        #expect(chat.turns.map(\.request.text) == ["First approved request", "Second approved request"])
    }

    @Test func reselectingTheCurrentAgentKeepsKeyApproval() async throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("First request")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }
        await chat.respond(approval, allow: true)
        let provider = try #require(chat.provider)

        chat.selectProvider(provider)
        await chat.send("Second request")

        #expect(await connector.requests.count == 2)
        #expect(chat.turns.map(\.request.text) == ["First request", "Second request"])
    }

    @Test func approvedSendLocksAgentSelectionDuringPreflight() async throws {
        let (preflights, entered) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { entered.finish(); release.finish() }
        release.yield()
        let result = reply([])
        let connector = ScriptedConnector(id: .anthropic, script: [
            { _, model in RawCompletion(object: result, model: model, stop: .complete) }
        ], availability: {
            entered.yield()
            var wait = releases.makeAsyncIterator()
            _ = await wait.next()
            return .ready
        })
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let replacement = try #require(chat.providers.first { $0.id == ConnectorID.codex.rawValue })
        var preflight = preflights.makeAsyncIterator()
        await chat.send("First request")
        _ = await preflight.next()
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }

        let resumed = Task { await chat.respond(approval, allow: true) }
        _ = await preflight.next()
        #expect(chat.isRunning)
        chat.selectProvider(replacement)
        #expect(chat.provider?.id == ConnectorID.anthropic.rawValue)

        release.yield()
        await resumed.value
        #expect(!chat.isRunning)
        #expect(chat.turns.last?.request.text == "First request")
    }

    @Test func transcribingDisablesTheComposerAtTheDisplayedProgress() async throws {
        let connector = ScriptedConnector(replies: [reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        editor.progress = "Transcribing"
        editor.progressStage = .transcribing
        editor.progressFraction = 0.62
        let recording = editor.recordingLabel(editor.project.media.source.contentKey)
        #expect(editor.agentChat.disabledReason == "The chat starts when \(recording) is transcribed · 62%.")
        await editor.agentChat.send("Wait for the words")
        #expect(await connector.requests.isEmpty)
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

    private final class ParallelGate: Sendable {
        struct State: Sendable {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }
        private let state = Mutex(State())

        var isOpen: Bool { state.withLock { $0.opened } }

        func wait() async {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { s -> Bool in
                    if s.opened { return true }
                    s.waiters.append(continuation)
                    return false
                }
                if ready { continuation.resume() }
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

    private nonisolated static func currentPromptMessage(_ instruction: String) -> String {
        let marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n"
        guard let range = instruction.range(of: marker) else { return instruction }
        let tail = instruction[range.upperBound...]
        return String(tail.prefix { $0 != "\n" })
    }

    private func openFiveQuestions(_ connector: ScriptedConnector) throws -> EditorModel {
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        return editor
    }

    @Test func aFullChatRefusalDuringPreflightStaysOnTheComposerAndRestoresTheDraft() async throws {
        let release = ParallelGate()
        let okReply = reply([])
        let connector = ScriptedConnector(authMethod: "plan", script: (0..<3).map { _ in
            { request, model in
                if Self.currentPromptMessage(request.instruction).contains("Start on Clip 1") { await release.wait() }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        var project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: (1...199).map { index in
            AgentTurn(id: "t\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Earlier request \(index)"),
                      connector: "claude-code", model: "default", state: .pending)
        })
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        defer { editor.close(); release.open() }
        let chat = editor.agentChat

        chat.aim = .clip("fq-clip-1")
        let running = Task { await chat.send("Start on Clip 1") }
        try #require(await TestDeadline.until { chat.workingRows.count >= 1 })
        // The CLI switches to a key: Clip 2 is admitted, then its preflight can't save it to wait for approval.
        await connector.setAuthMethod("api_key")
        chat.aim = .clip("fq-clip-2")
        chat.draft = "Tighten Clip 2"
        await chat.submitDraft()
        try #require(await TestDeadline.until { chat.notice != nil })
        #expect(chat.notice == "This chat is full. Start a new chat or remove queued requests.")
        #expect(chat.draft == "Tighten Clip 2")

        release.open()
        await running.value
        await chat.waitUntilIdle()
        // Clip 1's finish doesn't overwrite the refusal.
        #expect(chat.notice == "This chat is full. Start a new chat or remove queued requests.")
        #expect(await !connector.requests.contains { Self.currentPromptMessage($0.instruction).contains("Tighten Clip 2") })
    }

    @Test func queuedSendIntoAFullChatShowsTheReasonInline() async throws {
        let release = ParallelGate()
        let okReply = reply([])
        let connector = ScriptedConnector(script: (0..<2).map { _ in
            { request, model in
                if Self.currentPromptMessage(request.instruction).contains("Start on Clip 1") { await release.wait() }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        var project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: (1...199).map { index in
            AgentTurn(id: "t\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Earlier request \(index)"),
                      connector: "claude-code", model: "default", state: .pending)
        })
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        defer { editor.close(); release.open() }
        let chat = editor.agentChat

        chat.aim = .clip("fq-clip-1")
        let running = Task { await chat.send("Start on Clip 1") }
        try #require(await TestDeadline.until { chat.workingRows.count >= 1 })
        await chat.send("Follow-up on Clip 1")

        #expect(chat.notice == "This chat is full. Start a new chat or remove queued requests.")
        #expect(chat.queuedBubbles.isEmpty)
        release.open()
        await running.value
    }

    @Test func parallelClipsShowWorkingRowsQueuedBubblesWithRemoveAndPerTurnStop() async throws {
        let entered = Mutex(0)
        let bothIn = ParallelGate()
        let releaseClip1 = ParallelGate()
        let releaseClip2 = ParallelGate()
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let okReply = reply([])

        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                let message = Self.currentPromptMessage(request.instruction)
                if message.contains("First on Clip 1") {
                    if entered.withLock({ n -> Int in n += 1; return n }) == 2 { bothIn.open() }
                    await releaseClip1.wait()
                    return .init(object: okReply, model: model, stop: .complete)
                }
                if message.contains("Work on Clip 2") {
                    if entered.withLock({ n -> Int in n += 1; return n }) == 2 { bothIn.open() }
                    await releaseClip2.wait()
                    return .init(object: okReply, model: model, stop: .complete)
                }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseClip1.open(); releaseClip2.open() }
        let chat = editor.agentChat

        chat.aim = .clip(clip1)
        let running = Task { await chat.send("First on Clip 1") }
        try #require(await TestDeadline.until { chat.workingRows.count >= 1 })
        chat.aim = .clip(clip2)
        await chat.send("Work on Clip 2")
        await bothIn.wait()

        #expect(chat.disabledReason == nil)
        #expect(chat.workingRows.count == 2)
        #expect(Set(chat.workingRows.map(\.scopeLabel)) == ["Clip 1", "Clip 2"])
        #expect(chat.activeWorkerClipIDs.contains(clip1))
        #expect(chat.activeWorkerClipIDs.contains(clip2))

        // Queue two follow-ups on Clip 1 while both clips run; remove the second before it starts.
        chat.aim = .clip(clip1)
        await chat.send("Second on Clip 1")
        await chat.send("Third on Clip 1")
        #expect(chat.queuedBubbles.map(\.text) == ["Second on Clip 1", "Third on Clip 1"])
        #expect(chat.queuedBubbles.map(\.statusLabel) == ["Up next", "Queued"])
        #expect(chat.queuedBubbles.first?.workingRowLabel == "Queued · Clip 1")

        let third = try #require(chat.queuedBubbles.last)
        #expect(chat.removeQueued(id: third.id))
        #expect(chat.queuedBubbles.map(\.text) == ["Second on Clip 1"])

        // Stop ONLY Clip 1: Clip 2 keeps running, and Second on Clip 1 starts and completes.
        let clip1Row = try #require(chat.workingRows.first { $0.scopeLabel == "Clip 1" })
        chat.stop(turnID: clip1Row.id)
        releaseClip1.open()
        try #require(await TestDeadline.until { chat.queuedBubbles.isEmpty })
        #expect(chat.workingRows.contains { $0.scopeLabel == "Clip 2" })

        releaseClip2.open()
        await running.value
        await chat.waitUntilIdle()
        #expect(chat.workingRows.isEmpty)
        #expect(chat.turns.contains { $0.request.text == "First on Clip 1" && $0.state == .stopped })
        #expect(chat.turns.contains { $0.request.text == "Second on Clip 1" && $0.state == .kept })
        #expect(chat.turns.contains { $0.request.text == "Work on Clip 2" && $0.state == .kept })
        #expect(!chat.turns.contains { $0.request.text == "Third on Clip 1" })
    }

    @Test func spendHoldSharesVideoSpendBudgetAndWakesQueuedTurnOnRelease() async throws {
        let entered = Mutex(0)
        let twoIn = ParallelGate()
        let releaseFirst = ParallelGate()
        let releaseSecond = ParallelGate()
        let okReply = reply([])

        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                let message = Self.currentPromptMessage(request.instruction)
                if message.contains("Plan Clip 1") {
                    if entered.withLock({ n -> Int in n += 1; return n }) == 2 { twoIn.open() }
                    await releaseFirst.wait()
                } else if message.contains("Plan Clip 2") {
                    if entered.withLock({ n -> Int in n += 1; return n }) == 2 { twoIn.open() }
                    await releaseSecond.wait()
                }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseFirst.open(); releaseSecond.open() }
        editor.app.set("clips.autopilot.capUSD", .number(2.0))
        let chat = editor.agentChat
        #expect(chat.spendCap == 2)
        #expect(chat.capLeft == 2)

        chat.aim = .clip("fq-clip-1")
        let running = Task { await chat.send("Plan Clip 1", spendQuote: Decimal(string: "1.20")!) }
        try #require(await TestDeadline.until { chat.workingRows.count >= 1 })
        chat.aim = .clip("fq-clip-2")
        await chat.send("Plan Clip 2", spendQuote: Decimal(string: "0.80")!)
        await twoIn.wait()

        chat.aim = .clip("fq-clip-3")
        await chat.send("Plan Clip 3", spendQuote: Decimal(string: "0.50")!)

        #expect(chat.workingRows.count == 2)
        #expect(chat.capLeft == 0)
        let waiting = try #require(chat.queuedBubbles.first)
        #expect(waiting.text == "Plan Clip 3")
        #expect(waiting.statusLabel == "Waiting for cap")
        #expect(waiting.statusDetail?.contains("$0.50") == true)
        #expect(waiting.workingRowLabel == "Waiting for cap · Clip 3")

        releaseFirst.open()
        try #require(await TestDeadline.until { chat.queuedBubbles.isEmpty })
        releaseSecond.open()
        await running.value
        await chat.waitUntilIdle()

        #expect(chat.capLeft == 2)
        #expect(chat.turns.count == 3)
    }

    @Test func parallelTurnsOnOtherClipsDoNotPausePlaybackOrRebuildActiveClipPreview() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2", clip3 = "fq-clip-3"
        let entered = Mutex(0)
        let bothIn = ParallelGate()
        let release = ParallelGate()

        let clip2Call = call("propose_timeline", [
            "clipId": .string(clip2),
            "reason": .string("Reorder Clip 2 parts and speed it up"),
            "speed": .object(["rate": .number(1.2)]),
            "parts": .array([
                .object(["startWord": .number(32), "endWord": .number(43)]),
                .object(["startWord": .number(22), "endWord": .number(31)])
            ])
        ])
        let clip3Call = call("propose_timeline", ["clipId": .string(clip3), "reason": .string("Warm up Clip 3"), "look": .object(["id": .string("softSkin"), "amount": .number(60)])])
        let sharedPartCall = call("propose_timeline", [
            "clipId": .string(clip2),
            "reason": .string("Cut a word in a part shared with Clip 1"),
            "parts": .array([
                .object(["startWord": .number(8), "endWord": .number(14)]),
                .object(["startWord": .number(22), "endWord": .number(31)])
            ]),
            "cuts": .array([.object(["startWord": .number(10), "endWord": .number(10), "kind": .string("other"), "reason": .string("Trim shared word")])])
        ])
        let clip1Call = call("propose_timeline", ["clipId": .string(clip1), "reason": .string("Speed up Clip 1"), "speed": .object(["rate": .number(1.15)])])
        let clip2Reply = reply([clip2Call])
        let clip3Reply = reply([clip3Call])
        let sharedPartReply = reply([sharedPartCall])
        let clip1Reply = reply([clip1Call])

        let perfStep: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            if message.contains("Edit Clip 2") || message.contains("Edit Clip 3") {
                let isClip2 = message.contains("Edit Clip 2")
                for index in 1...20 {
                    await request.thoughtObserver?.publish("Streaming \(isClip2 ? "Clip 2" : "Clip 3") step \(index)")
                }
                if entered.withLock({ n -> Int in n += 1; return n }) == 2 { bothIn.open() }
                await release.wait()
                return .init(object: isClip2 ? clip2Reply : clip3Reply, model: model, stop: .complete)
            }
            if message.contains("Shared part") {
                return .init(object: sharedPartReply, model: model, stop: .complete)
            }
            return .init(object: clip1Reply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: perfStep, count: 4))

        let editor = try openFiveQuestions(connector)
        defer { editor.close(); release.open() }
        editor.setScope(clip1)
        editor.cancelPendingPreviewUpdate()
        await editor.start()
        try #require(editor.preview.installedTimeline != nil)
        editor.isPlaying = true

        let baselinePreviewRevision = editor.previewRevision
        let baselineTranscriptRevision = editor.transcriptLayoutRevision
        let startedAt = ContinuousClock.now

        let chat = editor.agentChat
        chat.aim = .clip(clip2)
        let running = Task { await chat.send("Edit Clip 2") }
        try #require(await TestDeadline.until { chat.workingRows.count >= 1 })
        chat.aim = .clip(clip3)
        await chat.send("Edit Clip 3")
        await bothIn.wait()
        release.open()
        await running.value
        await chat.waitUntilIdle()

        let elapsed = startedAt.duration(to: .now)
        #expect(elapsed < .seconds(5))
        // Parallel edits (including reordering Clip 2's parts) and 40 streamed thoughts on Clip 2 and Clip 3
        // must NOT pause Clip 1 or rebuild its preview/transcript.
        #expect(editor.isPlaying)
        #expect(editor.previewRevision == baselinePreviewRevision)
        #expect(editor.transcriptLayoutRevision == baselineTranscriptRevision)
        #expect(editor.project.clipControls.first { $0.clipId == clip2 }?.speed == 1.2)
        #expect(editor.project.edits.clips.first { $0.id == clip2 }?.parts?.count == 2)
        #expect(editor.project.clipControls.first { $0.clipId == clip3 } != nil)

        // Changing a part/word that Clip 1 shares MUST rebuild the active transcript layout and preview.
        chat.aim = .clip(clip2)
        await chat.send("Shared part edit on Clip 2")
        await chat.waitUntilIdle()
        #expect(editor.transcriptLayoutRevision > baselineTranscriptRevision)
        #expect(editor.previewRevision > baselinePreviewRevision)
        #expect(editor.project.edits.cutWordIds.contains("fq-11"))

        // Editing the active playing clip itself MUST still pause and schedule a preview rebuild.
        editor.isPlaying = true
        let preClip1Preview = editor.previewRevision
        chat.aim = .clip(clip1)
        await chat.send("Edit Clip 1")
        await chat.waitUntilIdle()
        #expect(!editor.isPlaying)
        #expect(editor.previewRevision > preClip1Preview)
        #expect(editor.project.clipControls.first { $0.clipId == clip1 }?.speed == 1.15)
    }

    /// With a proposal pending in Clip 1, rearranging only Clip 2's parts changes nothing Clip 1's transcript shows, so
    /// its content key (what decides a rebuild) stays the same: it follows the open clip's layout and proposal marks, not
    /// the project's revision.
    @Test func disjointEditKeepsTheTranscriptContentWhileAProposalIsPending() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let clip1Cut = call("propose_timeline", [
            "clipId": .string(clip1), "reason": .string("Open on the answer"),
            "parts": .array([
                .object(["startWord": .number(11), "endWord": .number(21)]),
                .object(["startWord": .number(0), "endWord": .number(10)])
            ])
        ])
        let clip2Reorder = call("propose_timeline", [
            "clipId": .string(clip2), "reason": .string("Reorder Clip 2 parts"),
            "parts": .array([
                .object(["startWord": .number(32), "endWord": .number(43)]),
                .object(["startWord": .number(22), "endWord": .number(31)])
            ])
        ])
        let clip1Reply = reply([clip1Cut]), clip2Reply = reply([clip2Reorder])
        let step: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            return .init(object: message.contains("Reorder Clip 2") ? clip2Reply : clip1Reply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 3))
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        editor.setScope(clip1)
        let chat = editor.agentChat
        chat.aim = .clip(clip1)
        await chat.send("Trim Clip 1")
        await chat.waitUntilIdle()
        try #require(chat.pendingCount > 0)
        let before = TranscriptTextView.Coordinator.Content(model: editor)
        let revision = editor.projectRevision

        chat.aim = .clip(clip2)
        await chat.send("Reorder Clip 2")
        await chat.waitUntilIdle()
        try #require(editor.project.edits.clips.first { $0.id == clip2 }?.parts?.count == 2)
        try #require(editor.projectRevision != revision)
        #expect(editor.activeClip?.id == clip1)
        #expect(TranscriptTextView.Coordinator.Content(model: editor) == before)
    }

    @Test func questionOnClipOneKeepsInboxNeedsYouAccurateWhileClipTwoRuns() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let qReply: JSONValue = .object([
            "say": .string("Which tone?"),
            "calls": .array([]),
            "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])])
        ])
        let okReply = reply([])
        let clip1Seen = Mutex(0)
        let connector = ScriptedConnector(script: (0..<4).map { _ in
            { request, model in
                let message = Self.currentPromptMessage(request.instruction)
                if message.contains("Tighten Clip 1") {
                    if clip1Seen.withLock({ n -> Int in n += 1; return n }) == 1 {
                        return .init(object: qReply, model: model, stop: .complete)
                    }
                    return .init(object: okReply, model: model, stop: .complete)
                }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let library = SkillLibrary.load(shared: try SharedResources.locate().root, data: dataRoot)
        let skill = try #require(library.entries.first { $0.resolved != nil }?.resolved)
        let chat = editor.agentChat

        chat.aim = .clip(clip1)
        await chat.send("Tighten Clip 1")
        #expect(chat.openQuestions.count == 1)
        #expect(chat.needsYouCount == 1)

        // Send a /skill on Clip 1 while Question 1 is open -> queued, never answers or stops Question 1.
        await chat.send("/\(skill.name)", skill: skill)
        #expect(chat.openQuestions.count == 1)
        #expect(chat.queuedBubbles.count == 1)
        #expect(chat.queuedBubbles.first?.skillName == skill.name)

        // Clip 2 runs and completes in parallel while Clip 1 waits on its question.
        chat.aim = .clip(clip2)
        await chat.send("Polish Clip 2")
        await chat.waitUntilIdle()
        #expect(chat.turns.contains { $0.request.text == "Polish Clip 2" && $0.state == .kept })
        #expect(chat.openQuestions.count == 1)

        // Answer Question 1 -> Clip 1 finishes and then the queued /skill runs.
        let paused = try #require(chat.openQuestions.first)
        await chat.answerQuestion(turnID: paused.turnID, answer: "Crisp")
        await chat.waitUntilIdle()
        #expect(chat.openQuestions.isEmpty)
        #expect(chat.queuedBubbles.isEmpty)
        #expect(chat.turns.last?.request.skill == skill)
    }

    @Test func paidChatReplyChargesTheVideoBudgetAndAReopenedEditorCountsIt() async throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        editor.app.set("clips.autopilot.capUSD", .number(1))
        let chat = editor.agentChat
        // Leave exactly $0.06 of the $1 cap: the price of one reply.
        let used = try #require(editor.videoSpendBudget.reservePurchase(Decimal(string: "0.94")!, extra: 0))
        used.capture(Decimal(string: "0.94")!)
        used.release()
        #expect(chat.capLeft == Decimal(string: "0.06")!)

        chat.aim = .clip("fq-clip-1")
        chat.draft = "First pass"
        await chat.submitDraft()
        guard case .approvalRequired(let approval) = chat.status else {
            Issue.record("Expected inline API-key approval"); return
        }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 1)
        #expect(chat.capLeft == 0)

        chat.aim = .clip("fq-clip-1")
        chat.draft = "Second pass"
        await chat.submitDraft()
        #expect(await connector.requests.count == 1)
        #expect(chat.queuedBubbles.first?.workingRowLabel == "Waiting for cap · Clip 1")

        let reopened = EditorModel(document: VoxClipDocument(project: editor.project, demo: true), app: editor.app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        // The reopened editor counts the saved chat charge (the $0.94 here was never recorded as a purchase).
        #expect(reopened.videoSpendBudget.spent == Decimal(string: "0.06")!)
    }

    @Test func answeringAPaidQuestionPastTheCapShowsTheCapReasonAndSendsNothing() async throws {
        var asking = reply([])
        if case .object(var object) = asking {
            object["question"] = .object(["text": .string("Should I trim?"), "answers": .array([.string("Yes"), .string("No")])])
            asking = .object(object)
        }
        let connector = ScriptedConnector(id: .anthropic, replies: [asking, reply([])])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        editor.app.set("clips.autopilot.capUSD", .number(1))
        let chat = editor.agentChat
        // Leave exactly $0.06 of the $1 cap: the price of one reply, which the question spends.
        let used = try #require(editor.videoSpendBudget.reservePurchase(Decimal(string: "0.94")!, extra: 0))
        used.capture(Decimal(string: "0.94")!)
        used.release()

        chat.aim = .clip("fq-clip-1")
        chat.draft = "First pass"
        await chat.submitDraft()
        guard case .approvalRequired(let approval) = chat.status else {
            Issue.record("Expected inline API-key approval"); return
        }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        let question = try #require(chat.openQuestions.first)
        #expect(chat.capLeft == 0)

        await chat.answerQuestion(turnID: question.turnID, answer: "Yes")
        #expect(chat.notice == "Needs $0.06 more — $0.00 left of $1.00 cap. Nothing was sent.")
        #expect(chat.openQuestions.map(\.turnID) == [question.turnID])
        #expect(await connector.requests.count == 1)
    }

    @Test func aReopenedEditorCountsEvictedChatSpend() throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        editor.app.set("clips.autopilot.capUSD", .number(1))
        var project = editor.project
        let bought = AgentTurn(id: "paid", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Paid"),
                               connector: "anthropic", model: "claude-sonnet-5-5", state: .kept,
                               events: [.init(kind: .bought, undoName: "Bought: Chat reply · $0.06", target: "Chat reply",
                                              at: Date(timeIntervalSince1970: 1_795_790_000))])
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [bought], evictedSpend: "0.12")
        let reopened = EditorModel(document: VoxClipDocument(project: project, demo: true), app: editor.app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        #expect(reopened.videoSpendBudget.spent == Decimal(string: "0.18")!)
    }

    @Test func steeringAPaidTurnPastTheCapShowsTheCapReasonAndSendsNothing() async throws {
        let entered = ParallelGate()
        let release = ParallelGate()
        let calls = Mutex(0)
        let okReply = reply([])
        let connector = ScriptedConnector(id: .anthropic, script: (0..<2).map { _ in
            { _, model in
                if calls.withLock({ n -> Int in n += 1; return n }) == 1 {
                    entered.open()
                    await release.wait()
                }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); release.open() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        editor.app.set("clips.autopilot.capUSD", .number(1))
        let chat = editor.agentChat
        // Leave exactly $0.06 of the $1 cap: the price of one reply.
        let used = try #require(editor.videoSpendBudget.reservePurchase(Decimal(string: "0.94")!, extra: 0))
        used.capture(Decimal(string: "0.94")!)
        used.release()

        chat.aim = .clip("fq-clip-1")
        chat.draft = "First pass"
        await chat.submitDraft()
        guard case .approvalRequired(let approval) = chat.status else {
            Issue.record("Expected inline API-key approval"); return
        }
        let running = Task { await chat.respond(approval, allow: true) }
        await entered.wait()

        chat.draft = "Also trim the ending"
        await chat.submitDraft(steer: true)
        #expect(chat.notice == "Needs $0.06 more — $0.00 left of $1.00 cap. Nothing was sent.")
        release.open()
        await running.value
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 1)
    }

    @Test func paidComposerRequestsCarryQuoteAndHoldUnknownModelAtConnectorMax() async throws {
        // 1. Known paid Claude model ($0.02–$0.06 -> quote $0.06) through the real composer path.
        let sonnetConnector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
        let editor = try openFiveQuestions(sonnetConnector)
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        editor.app.set("clips.autopilot.capUSD", .number(2))
        let chat = editor.agentChat

        chat.aim = .clip("fq-clip-1")
        chat.draft = "First pass"
        await chat.submitDraft()
        guard case .approvalRequired(let approval) = chat.status else {
            Issue.record("Expected inline API-key approval"); return
        }
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        #expect(await sonnetConnector.requests.count == 1)

        // The first pass charged its $0.06 quote. Spend down to $0.04 remaining — below the $0.06 displayed quote.
        let used = try #require(editor.videoSpendBudget.reservePurchase(Decimal(string: "1.90")!, extra: 0))
        used.capture(Decimal(string: "1.90")!)
        used.release()
        #expect(chat.capLeft == Decimal(string: "0.04")!)

        chat.aim = .clip("fq-clip-1")
        chat.draft = "Tighten Clip 1"
        await chat.submitDraft()
        #expect(await sonnetConnector.requests.count == 1)
        let waiting = try #require(chat.queuedBubbles.first)
        #expect(waiting.workingRowLabel == "Waiting for cap · Clip 1")
        #expect(chat.activity.queuedTurns.first?.spendQuoteUSD == Decimal(string: "0.06")!)
        #expect(waiting.statusDetail?.contains("$0.02") == true)

        // 2. Unknown model on a paid connector holds the connector's maximum quote ($0.15 for Anthropic).
        let customConnector = ScriptedConnector(id: .anthropic, replies: [reply([])])
        let customEditor = try openFiveQuestions(customConnector)
        defer { customEditor.close() }
        customEditor.app.set("llm.model.anthropic", .string("claude-custom-unknown"))
        customEditor.app.set("clips.autopilot.capUSD", .number(2))
        let customSpend = try #require(customEditor.videoSpendBudget.reservePurchase(Decimal(string: "1.90")!, extra: 0))
        customSpend.capture(Decimal(string: "1.90")!)
        customSpend.release()
        let customChat = customEditor.agentChat
        #expect(customChat.capLeft == Decimal(string: "0.10")!)

        customChat.aim = .clip("fq-clip-1")
        customChat.draft = "Polish Clip 1"
        await customChat.submitDraft()
        #expect(await customConnector.requests.isEmpty)
        let customWaiting = try #require(customChat.queuedBubbles.first)
        #expect(customWaiting.workingRowLabel == "Waiting for cap · Clip 1")
        #expect(customChat.activity.queuedTurns.first?.spendQuoteUSD == Decimal(string: "0.15")!)
        #expect(customWaiting.statusDetail?.contains("$0.05") == true)
    }

    @MainActor private final class GatedPreviewEngine: PreviewEngine {
        let events: AsyncStream<PreviewEvent>
        private let continuation: AsyncStream<PreviewEvent>.Continuation
        private(set) var installedTimeline: RenderTimeline?
        private(set) var isPlaying = false
        private(set) var editedTime = 0.0
        private(set) var updateStartControlsCounts: [Int] = []
        var pauseFirstUpdateAndCancel = false
        var enteredUpdate: ParallelGate?
        var releaseUpdate: ParallelGate?
        var currentControlsCount: () -> Int = { 0 }
        /// Runs during each update, after it installs: a save made while the render installs.
        var onUpdate: ((Int) -> Void)?
        private(set) var updateCalls = 0

        init() { (events, continuation) = AsyncStream.makeStream() }
        func load(_ request: RenderRequest) async throws {
            installedTimeline = request.timeline
        }
        func update(_ request: RenderRequest) async throws {
            let startCount = currentControlsCount()
            if pauseFirstUpdateAndCancel {
                pauseFirstUpdateAndCancel = false
                enteredUpdate?.open()
                await releaseUpdate?.wait()
                // Simulate preparation rejecting the invalidated baseline before installing.
                throw CancellationError()
            }
            updateStartControlsCounts.append(startCount)
            installedTimeline = request.timeline
            updateCalls += 1
            onUpdate?(updateCalls)
        }
        func seek(to editedTime: Double, exact: Bool) async throws {}
        func play() { isPlaying = true }
        func pause() { isPlaying = false }
        func close() { isPlaying = false; installedTimeline = nil; continuation.finish() }
    }

    #if DEBUG
    private func openGatedPreview() throws -> (EditorModel, GatedPreviewEngine) {
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        let preview = GatedPreviewEngine()
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: preview)
        editor.mediaResolved = true
        editor.refresh()
        return (editor, preview)
    }

    /// Saves `speed` for `clipID` straight into the document, as a save that schedules no preview update would.
    private func saveSpeed(_ speed: Double, clipID: String, in editor: EditorModel) {
        var next = editor.project
        next.clipControls.removeAll { $0.clipId == clipID }
        next.clipControls.append(ProjectClipControls(clipId: clipID, speed: speed))
        editor.document.replaceProject(next)
    }

    /// Another clip saving during every preview build changes none of Clip 1's render inputs, so Clip 1's first render
    /// installs instead of being discarded and rebuilt until the saves stop.
    @Test func unrelatedSavesDuringEveryPreviewBuildStillInstallTheActiveClip() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let (editor, preview) = try openGatedPreview()
        defer { editor.close() }
        editor.setScope(clip1)
        editor.cancelPendingPreviewUpdate()
        let expected = try RenderCallerInputs.timeline(project: editor.project, clipID: clip1).duration
        preview.onUpdate = { [unowned editor] call in
            if call <= 20 { self.saveSpeed(1 + Double(call) / 100, clipID: clip2, in: editor) }
        }
        let installs = editor.previewInstallCountForAudit
        await editor.updatePreview(load: false)
        await editor.waitForPendingPreviewForAudit()
        #expect(preview.updateCalls == 1)
        #expect(editor.previewInstallCountForAudit == installs + 1)
        #expect(abs((preview.installedTimeline?.duration ?? 0) - expected) < 0.01)
    }

    /// When Clip 1's own inputs change during every build, the editor rebuilds at most 3 times in a row, then installs
    /// the latest complete render and builds once more.
    @Test func activeClipChangingDuringEveryBuildInstallsAfterThreeRetries() async throws {
        let clip1 = "fq-clip-1"
        let (editor, preview) = try openGatedPreview()
        defer { editor.close() }
        editor.setScope(clip1)
        editor.cancelPendingPreviewUpdate()
        preview.onUpdate = { [unowned editor] call in
            if call <= 6 { self.saveSpeed(1 + Double(call) / 100, clipID: clip1, in: editor) }
        }
        let installs = editor.previewInstallCountForAudit
        await editor.updatePreview(load: false)
        await editor.waitForPendingPreviewForAudit()
        #expect(preview.updateCalls == 7)
        #expect(editor.previewInstallCountForAudit == installs + 2)
        let expected = try RenderCallerInputs.timeline(project: editor.project, clipID: clip1).duration
        #expect(abs((preview.installedTimeline?.duration ?? 0) - expected) < 0.01)
    }

    @Test func switchingToClipOneWhileClipTwoSavesReschedulesInvalidatedPreview() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let clip2InFlight = ParallelGate()
        let releaseClip2 = ParallelGate()
        let clip2Call = call("propose_timeline", ["clipId": .string(clip2), "reason": .string("Speed up Clip 2"), "speed": .object(["rate": .number(1.2)])])
        let clip2Reply = reply([clip2Call])
        let connector = ScriptedConnector(script: [{ _, model in
            clip2InFlight.open()
            await releaseClip2.wait()
            return .init(object: clip2Reply, model: model, stop: .complete)
        }])

        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        let preview = GatedPreviewEngine()
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: preview)
        preview.currentControlsCount = { editor.project.clipControls.count }
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        defer { editor.close(); releaseClip2.open() }

        // Start viewing Clip 2.
        editor.setScope(clip2)
        editor.cancelPendingPreviewUpdate()
        await editor.updatePreview(load: true)
        let clip2Duration = try #require(preview.installedTimeline?.duration)
        let expectedClip1Duration = try RenderCallerInputs.timeline(project: editor.project, clipID: clip1).duration
        #expect(abs(clip2Duration - expectedClip1Duration) > 0.1)

        // Start a parallel edit on Clip 2 and pause it before it saves.
        let chat = editor.agentChat
        chat.aim = .clip(clip2)
        let clip2Turn = Task { await chat.send("Speed up Clip 2") }
        await clip2InFlight.wait()

        // Switch to Clip 1 and hold its in-flight preview while Clip 2 saves.
        let enteredUpdate = ParallelGate()
        let releaseUpdate = ParallelGate()
        preview.pauseFirstUpdateAndCancel = true
        preview.enteredUpdate = enteredUpdate
        preview.releaseUpdate = releaseUpdate
        defer { releaseUpdate.open() }

        editor.setScope(clip1)
        editor.cancelPendingPreviewUpdate()
        let firstBuild = Task { await editor.updatePreview(load: false) }
        await enteredUpdate.wait()

        // Let Clip 2 save while Clip 1's preview build is awaiting preparation/install.
        releaseClip2.open()
        try #require(await TestDeadline.until { editor.project.clipControls.contains { $0.clipId == clip2 } })
        releaseUpdate.open()
        await firstBuild.value
        await clip2Turn.value
        await chat.waitUntilIdle()
        await editor.waitForPendingPreviewForAudit()

        #expect(editor.activeClip?.id == clip1)
        let installedDuration = try #require(preview.installedTimeline?.duration)
        #expect(abs(installedDuration - expectedClip1Duration) < 0.01)
        #expect(preview.updateStartControlsCounts.last == 1)
    }
    #endif

    @Test func chatRangeAimMatchesCorePlanAfterRestoringStoryPacingPause() async throws {
        // Single-recording transcript with a 0.8s pacing pause inside part 1 of a 2-part story clip.
        let words: [TimedWord] = [
            TimedWord(id: "sp-0", text: "One", start: 0.0, end: 0.4),
            TimedWord(id: "sp-1", text: "two", start: 0.45, end: 0.85),
            // 0.85 -> 1.65 is an 0.80s pacing pause (auto-cut down to 0.12s when pacingPauseCuts[id] == true).
            TimedWord(id: "sp-2", text: "three", start: 1.65, end: 2.05),
            TimedWord(id: "sp-3", text: "four", start: 2.10, end: 2.50),
            TimedWord(id: "sp-4", text: "five", start: 3.00, end: 3.40),
            TimedWord(id: "sp-5", text: "six", start: 3.45, end: 3.85),
        ]
        let pacingPauses = try detectPauses(words, thresholdSeconds: 0.4)
        let pause = try #require(pacingPauses.first { $0.afterIndex == 1 })
        var storyClip = ClipRange(
            id: "story-1",
            startWordId: "sp-0",
            endWordId: "sp-5",
            parts: [
                ClipPart(id: "p1", startWordId: "sp-0", endWordId: "sp-3"),
                ClipPart(id: "p2", startWordId: "sp-4", endWordId: "sp-5"),
            ],
            kind: .story
        )
        storyClip.pacingPauseCuts = [pause.id: true]

        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        var project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        project.transcript?.words = words
        project.transcript?.durationSeconds = 5.0
        project.media.source.durationSeconds = 5.0
        project.edits.pauseThresholdSeconds = 1.0
        project.edits.pauseKeepSeconds = 0.15
        project.edits.cutWordIds = []
        project.edits.cutPauseIds = []
        project.edits.keptPauseIds = []
        project.edits.corrections = [:]
        project.edits.clips = [storyClip]
        project.edits.activeClipId = storyClip.id

        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        defer { editor.close() }

        let targetSourceRange = 3.00...3.85
        let beforeDuration = try #require(editor.renderTimeline?.duration)

        // Restore the auto-cut pacing pause and verify cached renderTimeline + chatRangeAim match Core.
        var restored = editor.project
        restored.edits.keptPauseIds = [pause.id]
        editor.document.replaceProject(restored)
        editor.refresh()

        let editorAim = try #require(editor.chatRangeAim(targetSourceRange, clipID: storyClip.id))
        let coreTimeline = try RenderCallerInputs.timeline(project: editor.project, clipID: storyClip.id)
        let coreAim = AgentAim.range(
            storyClip.id,
            start: coreTimeline.mapTime(targetSourceRange.lowerBound),
            end: coreTimeline.mapEndTime(targetSourceRange.upperBound)
        ).normalized(duration: coreTimeline.duration, frameRate: editor.timelineFrameRate, sampleRate: coreTimeline.sampleRate)

        #expect(coreTimeline.duration > beforeDuration + 0.5)
        #expect(editorAim == coreAim)
        #expect(editor.renderTimeline?.duration == coreTimeline.duration)
    }

    /// Five Questions with the later clip stored first, so storage order is the reverse of tab order (Clip 1 = `earlyID`).
    private func openReversedClips(_ connector: ScriptedConnector, lateID: String, earlyID: String) throws -> EditorModel {
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        var project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        project.edits.clips = [
            ClipRange(id: lateID, startWordId: "fq-23", endWordId: "fq-44"),
            ClipRange(id: earlyID, startWordId: "fq-1", endWordId: "fq-22"),
        ]
        project.edits.activeClipId = earlyID
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        return editor
    }

    /// Working, queued and question rows read in clip tab order even when Clip 2 started, queued and asked first. Only
    /// the presentation is sorted: the scheduler keeps its own order.
    @Test func workingQueuedAndQuestionRowsAreListedInClipTabOrder() async throws {
        let lateID = "late-clip", earlyID = "early-clip"
        let lateRunning = ParallelGate(), earlyRunning = ParallelGate(), release = ParallelGate()
        let qReply: JSONValue = .object([
            "say": .string("Which tone?"),
            "calls": .array([]),
            "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])])
        ])
        let okReply = reply([])
        let step: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            if message.contains("Ask") { return .init(object: qReply, model: model, stop: .complete) }
            if message.contains("Work late") { lateRunning.open(); await release.wait() }
            if message.contains("Work early") { earlyRunning.open(); await release.wait() }
            return .init(object: okReply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 8))
        let editor = try openReversedClips(connector, lateID: lateID, earlyID: earlyID)
        defer { editor.close(); release.open() }
        let chat = editor.agentChat

        chat.aim = .clip(lateID)
        let late = Task { await chat.send("Work late clip") }
        await lateRunning.wait()
        chat.aim = .clip(earlyID)
        let early = Task { await chat.send("Work early clip") }
        await earlyRunning.wait()
        try #require(await TestDeadline.until { chat.workingRows.count == 2 })
        #expect(chat.workingRows.map(\.scopeLabel) == ["Clip 1", "Clip 2"])

        chat.aim = .clip(lateID)
        await chat.send("Follow up late clip")
        chat.aim = .clip(earlyID)
        await chat.send("Follow up early clip")
        try #require(chat.queuedBubbles.count == 2)
        #expect(chat.queuedBubbles.map(\.scopeLabel) == ["Clip 1", "Clip 2"])
        #expect(chat.activity.queuedTurns.map(\.request.text) == ["Follow up late clip", "Follow up early clip"])

        release.open()
        await late.value
        await early.value
        await chat.waitUntilIdle()

        chat.aim = .clip(lateID)
        await chat.send("Ask late clip")
        chat.aim = .clip(earlyID)
        await chat.send("Ask early clip")
        try #require(await TestDeadline.until { chat.openQuestions.count == 2 })
        #expect(chat.openQuestions.map { chat.scopeLabel($0.scope) } == ["Clip 1", "Clip 2"])
        chat.stop()
    }

    @Test func workingQueuedAndQuestionRowsUseClipTabOrderRatherThanStorageOrder() async throws {
        let lateID = "late-clip", earlyID = "early-clip"
        let lateRunning = ParallelGate()
        let releaseLate = ParallelGate()
        let qReply: JSONValue = .object([
            "say": .string("Which tone?"),
            "calls": .array([]),
            "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])])
        ])
        let okReply = reply([])
        let step: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            if message.contains("Ask early") {
                return .init(object: qReply, model: model, stop: .complete)
            }
            if message.contains("Work late") {
                lateRunning.open()
                await releaseLate.wait()
                return .init(object: okReply, model: model, stop: .complete)
            }
            return .init(object: okReply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))

        let editor = try openReversedClips(connector, lateID: lateID, earlyID: earlyID)
        defer { editor.close(); releaseLate.open() }

        // Tab numbering: earlier clip is Clip 1, later clip is Clip 2.
        #expect(editor.clipNumber(earlyID) == 1)
        #expect(editor.clipNumber(lateID) == 2)

        let chat = editor.agentChat
        // 1. Pause a question on the earlier clip -> question label must be Clip 1.
        chat.aim = .clip(earlyID)
        await chat.send("Ask early clip")
        let paused = try #require(chat.openQuestions.first)
        #expect(chat.scopeLabel(paused.scope) == "Clip 1")

        // 2. Start a running turn on the later clip -> Working row must be Clip 2.
        chat.aim = .clip(lateID)
        let running = Task { await chat.send("Work late clip") }
        await lateRunning.wait()
        let lateRow = try #require(chat.workingRows.first)
        #expect(lateRow.scopeLabel == "Clip 2")

        // 3. Queue a follow-up on the later clip -> Queued row must be Clip 2, and queue a skill on early clip -> Clip 1.
        await chat.send("Follow up late clip")
        let lateQueued = try #require(chat.queuedBubbles.first { $0.text == "Follow up late clip" })
        #expect(lateQueued.scopeLabel == "Clip 2")
        #expect(lateQueued.workingRowLabel == "Queued · Clip 2")

        let library = SkillLibrary.load(shared: try SharedResources.locate().root, data: dataRoot)
        let skill = try #require(library.entries.first { $0.resolved != nil }?.resolved)
        chat.aim = .clip(earlyID)
        await chat.send("/\(skill.name)", skill: skill)
        let earlyQueued = try #require(chat.queuedBubbles.first { $0.skillName == skill.name })
        #expect(earlyQueued.scopeLabel == "Clip 1")
        #expect(earlyQueued.workingRowLabel == "Queued · Clip 1")

        releaseLate.open()
        await running.value
        chat.stop()
    }

    #if DEBUG
    @Test func composerStopReadsStopAllAndAnnouncesWhenMultipleRequestsRun() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let clip1In = ParallelGate(), clip2In = ParallelGate()
        let releaseAll = ParallelGate()
        let okReply = reply([])
        let step: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            if message.contains("Clip 1") { clip1In.open() }
            if message.contains("Clip 2") { clip2In.open() }
            try await withTaskCancellationHandler {
                await releaseAll.wait()
                try Task.checkCancellation()
            } onCancel: {
                releaseAll.open()
            }
            return .init(object: okReply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseAll.open() }
        let chat = editor.agentChat

        // 1 running request -> plain "Stop".
        chat.aim = .clip(clip1)
        let first = Task { await chat.send("Polish Clip 1") }
        await clip1In.wait()
        try #require(await TestDeadline.until { chat.workingRows.count == 1 })
        #expect(chat.composerStopLabel == "Stop")
        #expect(chat.composerStopHelp == "Stop at the next safe point")

        // 2 running requests -> "Stop all (2)".
        chat.aim = .clip(clip2)
        await chat.send("Polish Clip 2")
        await clip2In.wait()
        try #require(await TestDeadline.until { chat.workingRows.count == 2 })
        #expect(chat.composerStopLabel == "Stop all (2)")
        #expect(chat.composerStopHelp == "Stop all 2 running requests at the next safe point")

        // Composer Stop / Escape stops all running requests and announces it.
        chat.stopFromComposer()
        #expect(editor.announcements.contains("Stopping all 2 requests."))
        await first.value
        await chat.waitUntilIdle()
        #expect(chat.workingRows.isEmpty)
        #expect(chat.composerStopLabel == "Stop")

        // Verify AgentChatComposer wires both the Stop button and Escape to stopFromComposer().
        let source = try String(contentsOfFile: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoxClip/AgentChatComposer.swift").path, encoding: .utf8)
        #expect(source.contains("Button(chat.composerStopLabel) { chat.stopFromComposer() }"))
        #expect(source.contains("chat.stopFromComposer()"))
    }

    /// Stop all cancels a request still in its connector check as well as running ones, so the label, its help and the
    /// announcement count it too.
    @Test func composerStopCountsARequestStillInPreflight() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let clip1In = ParallelGate(), releaseAll = ParallelGate()
        let probing = ParallelGate(), releaseProbe = ParallelGate()
        let okReply = reply([])
        let step: ScriptedConnector.Reply = { _, model in
            clip1In.open()
            try await withTaskCancellationHandler {
                await releaseAll.wait()
                try Task.checkCancellation()
            } onCancel: {
                releaseAll.open()
            }
            return .init(object: okReply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4), availability: {
            if clip1In.isOpen {
                probing.open()
                await releaseProbe.wait()
            }
            return .ready
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseAll.open(); releaseProbe.open() }
        let chat = editor.agentChat

        chat.aim = .clip(clip1)
        let first = Task { await chat.send("Polish Clip 1") }
        await clip1In.wait()
        try #require(await TestDeadline.until { chat.workingRows.count == 1 })

        // Clip 2 is still checking its connector: it has no Working row yet, but Stop all cancels it too.
        chat.aim = .clip(clip2)
        let second = Task { await chat.send("Polish Clip 2") }
        await probing.wait()
        #expect(await TestDeadline.until { chat.composerStopLabel == "Stop all (2)" })
        #expect(chat.workingRows.count == 1)
        #expect(chat.composerStopHelp == "Stop all 2 running requests at the next safe point")

        chat.stopFromComposer()
        #expect(editor.announcements.contains("Stopping all 2 requests."))
        releaseProbe.open()
        await first.value
        await second.value
        await chat.waitUntilIdle()
        #expect(chat.composerStopLabel == "Stop")
        #expect(await connector.requests.count == 1)
    }
    #endif
}
