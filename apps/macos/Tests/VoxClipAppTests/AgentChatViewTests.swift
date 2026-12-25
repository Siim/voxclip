import AppKit
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipTestSupport
@testable import VoxClip

/// A key store with no keys, so chat tests never reach the keychain.
struct ChatTestKeys: ProviderKeyStore {
    func hasKey(for provider: String) async -> Bool { false }
    func save(_ value: String, for provider: String) async throws { throw SecretError.disabled }
}

@MainActor final class AgentChatViewTests {
    @Test func keptClaudeRevisionShowsItsVersion() async throws {
        struct Replay: Decodable {
            let project: JSONValue
            let request: String
            let replies: [JSONValue]
            let aimedRevisionReply: JSONValue
        }
        let shared = try SharedResources.locate()
        let replay = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: shared.root
            .appendingPathComponent("fixtures/agent-chat/replays/review-decisions.json")))
        let project = try ProjectJSON.decode(JSONEncoder().encode(replay.project))
        let session = try AgentChatSession(project: project, shared: shared,
            connector: ScriptedConnector(replies: replay.replies + [replay.aimedRevisionReply]), model: "fixture", defaultMode: .claude)
        await session.send(.init(text: replay.request))
        let original = try #require(session.project.agentThread?.turns.last)
        let selected = try #require(original.changes.last)
        await session.send(.init(text: "Reconsider this word.", aim: .change(original.id, change: selected.id)))
        let kept = try AgentTurns.keepChange(session.project, turnId: original.id, changeId: selected.id)
        let editor = try open()
        defer { editor.close() }
        editor.replace(kept, name: "Fixture kept revision")
        let chat = editor.agentChat
        let row = try #require(chat.reviewRows.first { $0.change.id == selected.id })
        #expect(row.change.reviewVersion == 2)
        #expect(chat.reviewMarker(row) == "Kept · v2")
    }

    @Test func pictureMarkPausesMovesResizesAndClearsInComposer() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        #expect(FrameMarkComposer.showsTool(playing: false, hasPicture: true))
        #expect(!FrameMarkComposer.showsTool(playing: true, hasPicture: true))
        #expect(!FrameMarkComposer.showsTool(playing: false, hasPicture: false))
        let centered = FrameMarkComposer.keyboardBox
        let moved = FrameMarkComposer.nudge(centered, dx: 0.02, dy: 0, resize: false)
        let resized = FrameMarkComposer.nudge(moved, dx: 0.02, dy: 0, resize: true)
        let source = try #require(resized.region)
        #expect(abs(source.x - 0.395) < 1e-9)
        #expect(abs(source.width - 0.27) < 1e-9)
        let mark = AgentAim.mark(editor.renderedActiveClipID, seconds: 12, shape: resized)
        let previous = AgentAim.moment(editor.renderedActiveClipID, seconds: 12)
        chat.frameMarks.remember(.init(aim: mark, previous: previous, capture: { throw CancellationError() }))
        chat.aim = mark
        #expect(chat.aimLabel(chat.currentAim)?.hasPrefix("Mark at 0:12 · ") == true)
        chat.undoMark()
        #expect(chat.currentAim == previous)
        chat.aim = mark
        chat.clearAim()
        #expect(chat.currentAim == .clip(editor.renderedActiveClipID))
    }

    @Test func markGoesOnlyToTheChosenConnector() async throws {
        let done = JSONValue.object(["say": .string("Blurred it."), "calls": .array([]), "done": .bool(true)])
        let chosen = ScriptedConnector(replies: [done])
        let unchosen = ScriptedConnector(id: .codex, replies: [done])
        await chosen.setImageSupport(true)
        await unchosen.setImageSupport(true)
        let editor = try open(chosen)
        defer { editor.close() }
        // Both are registered, so a Send that picked the wrong one would reach it.
        editor.app.connectorOverride = { id in id == ConnectorID.codex.rawValue ? unchosen : chosen }
        let chat = editor.agentChat
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        chat.aim = try #require(AgentAim.mark(editor.renderedActiveClipID, seconds: 1, shape: shape, project: editor.project))
        await chat.send("Blur this.")
        let sent = await chosen.requests
        #expect(sent.count == 1 && sent.first?.instruction.contains("\"kind\":\"mark\"") == true)
        #expect(await unchosen.requests.isEmpty)
    }

    #if DEBUG
    /// r23 C4 (EE4): the document closes while an ordinary idle Send waits for its marked picture, and the editor is released
    /// while the chat itself lives on. When the picture comes back, the stopped run builds nothing: it never reads the released
    /// editor (that would trap on `unowned`), announces nothing and sends nothing.
    @Test func closingTheDocumentWhileASendAwaitsItsPictureNeverReadsTheReleasedEditor() async throws {
        let done = JSONValue.object(["say": .string("Blurred it."), "calls": .array([]), "done": .bool(true)])
        let connector = ScriptedConnector(replies: [done])
        await connector.setImageSupport(true)
        let (shell, document) = try await openInShell(connector)
        let (entered, capturing) = AsyncStream<Void>.makeStream()
        // A capture still decoding its frame finishes when it finishes: the hold ignores the run's cancellation.
        let captureHeld = ParallelGate()
        weak var closedEditor: EditorModel?
        let chat: AgentChatViewModel
        let sending: Task<Void, Never>
        do {
            let editor = try #require(shell.editor)
            closedEditor = editor
            chat = editor.agentChat
            let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
            let mark = try #require(AgentAim.mark(editor.renderedActiveClipID, seconds: 1, shape: shape, project: editor.project))
            chat.frameMarks.remember(.init(aim: mark, previous: .clip(editor.renderedActiveClipID), capture: {
                capturing.yield(())
                await captureHeld.wait()
                throw CancellationError()
            }))
            chat.aim = mark
            chat.draft = "Blur this."
            sending = Task { await chat.submitDraft(steer: false) }
        }
        for await _ in entered { break }
        let session = try #require(chat.sessionForTesting)
        // The unsaved-document review closes the project: the shell detaches and drops the last owner of the editor.
        shell.documentWillClose(document)
        #expect(shell.editor == nil && document.editorModel == nil)
        try #require(await TestDeadline.until(timeout: .seconds(10)) { closedEditor == nil })
        captureHeld.open()
        await sending.value
        // The stopped run winds down after the sender: wait for it to leave the session.
        try #require(await TestDeadline.until(timeout: .seconds(10)) { !session.isRunning })
        #expect(await connector.requests.isEmpty)
        // The composer's sender keeps the chat, not its editor; the chat outlives the run here as it does in the app.
        withExtendedLifetime(chat) {}
    }

    /// r23 C4 (LIFETIME1): the editor closes during a run while its Send is still outstanding, and only the sender keeps the
    /// chat. The reply that comes back afterwards winds the run down without reading the released editor, and nothing else is
    /// sent. No wait for the turn to settle before the close.
    @Test func closingTheEditorDuringARunNeverReadsItAgain() async throws {
        let read = JSONValue.object(["tool": .string("read_clips"), "args": .object([:])])
        let readStep = JSONValue.object(["say": .string("Reading the clip."), "calls": .array([read]), "done": .bool(false)])
        let done = JSONValue.object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let replyHeld = ParallelGate()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                await replyHeld.wait()
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: done, model: model, stop: .complete) }
        ])
        let (shell, document) = try await openInShell(connector)
        weak var closedEditor: EditorModel?
        let chat: AgentChatViewModel
        let sending: Task<Void, Never>
        do {
            let editor = try #require(shell.editor)
            closedEditor = editor
            chat = editor.agentChat
            chat.draft = "Tidy this clip."
            sending = Task { await chat.submitDraft(steer: false) }
        }
        for await _ in entered { break }
        let session = try #require(chat.sessionForTesting)
        shell.documentWillClose(document)
        try #require(await TestDeadline.until(timeout: .seconds(10)) { closedEditor == nil })
        replyHeld.open()
        await sending.value
        try #require(await TestDeadline.until(timeout: .seconds(10)) { !session.isRunning })
        #expect(await connector.requests.count == 1)
        withExtendedLifetime(chat) {}
    }

    /// An editor the shell owns, as an opened document's is, so closing the document releases it (r23 C4).
    private func openInShell(_ connector: ScriptedConnector) async throws -> (WorkspaceShell, VoxClipDocument) {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        app.set("llm.connector", .string(connector.id.rawValue))
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/projects/clip-from-long-take.voxclip")
        let document = VoxClipDocument(project: try ProjectJSON.decode(Data(contentsOf: fixture)), demo: true)
        let shell = WorkspaceShell(app: app)
        await shell.attachForTesting(document, selection: .fullTake)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        return (shell, document)
    }
    #endif

    /// #114 H1: a steer whose marked frame was cut goes out with its clip, and the line says so about that queued message.
    /// It doesn't follow the composer: pointing at another mark, clearing it or restoring it leaves the line as it is.
    @Test func steerWhoseMarkedFrameWasCutSaysItWentWithItsClip() async throws {
        let read = JSONValue.object(["tool": .string("read_clips"), "args": .object([:])])
        let readStep = JSONValue.object(["say": .string("Reading the clip."), "calls": .array([read]), "done": .bool(false)])
        let askStep = JSONValue.object(["say": .string("Which part should I blur?"), "calls": .array([]), "done": .bool(true)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in .init(object: readStep, model: model, stop: .complete) },
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: readStep, model: model, stop: .complete)
            },
            { _, model in .init(object: askStep, model: model, stop: .complete) }
        ])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let clipID = try #require(editor.renderedActiveClipID)
        let sending = Task { await chat.send("Tidy this clip.") }
        for await _ in entered { break }
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let mark = try #require(AgentAim.mark(clipID, seconds: 1, shape: shape, project: editor.project))
        chat.aim = mark
        await chat.send("Blur this.", steer: true)
        chat.clearAim()
        var project = editor.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == clipID })
        let source = try #require(mark.sourceSeconds)
        let later = try #require(editor.words.first { $0.start > source + 0.5 })
        project.edits.clips[index].startWordId = later.id
        editor.replace(project, name: "Trim the opening")
        chat.syncProject()
        #expect(chat.notice == nil)
        // The creator points at a mark that survives the trim before the steer goes out.
        let surviving = try #require(AgentAim.mark(clipID, seconds: 1, shape: .box(.init(x: 0.1, y: 0.1, width: 0.2, height: 0.2)), project: editor.project))
        #expect(!surviving.isSameMark(mark))
        chat.aim = surviving
        release.yield(())
        await sending.value
        #expect(await connector.requests.count == 3)
        let said = AgentChatViewModel.markCutRequestNotice(.clip(clipID))
        #expect(said == "A message’s marked frame was cut, so it went out with its clip.")
        #expect(chat.notice == said)
        chat.clearAim()
        #expect(chat.notice == said)
        chat.aim = surviving
        #expect(chat.notice == said)
    }

    @Test func restoredMarkOnASpedUpClipRecapturesAtItsRenderedTime() throws {
        struct Vector: Decodable { let project: String, clipId: String, speed: Double, seconds: Double, shape: FrameMark, rendered: Double }
        let shared = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let vector = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: shared.appendingPathComponent("agent-chat/mark-speed.json")))
        var unspeeded = try ContextDemoProject.upgradeToV4(ProjectJSON.decode(Data(contentsOf: shared.appendingPathComponent(vector.project))))
        unspeeded.edits.activeClipId = vector.clipId
        var project = unspeeded
        project.clipControls = [ProjectClipControls(clipId: vector.clipId, speed: vector.speed)]
        let mark = try #require(AgentAim.mark(vector.clipId, seconds: vector.seconds, shape: vector.shape, project: project))
        // After shows the 2× clip: the frame where that composition shows it, labelled with the edited time.
        let viewer = AgentChatViewModel.MarkViewer(project: project, paused: true, showsAfter: true)
        let placed = try #require(AgentChatViewModel.viewerPlacement(mark, viewer: viewer))
        #expect(abs(placed.rendered - vector.rendered) < 1e-6)
        #expect(placed.aim.seconds.map(AgentAim.time) == AgentAim.time(vector.seconds))
        // While a 2× update is still pending, the installed composition is unspeeded: time and frame both come from it.
        let pending = try #require(AgentChatViewModel.viewerPlacement(mark, viewer: .init(project: unspeeded, paused: true, showsAfter: true)))
        #expect(abs(pending.rendered - vector.seconds) < 1e-6)
        #expect(pending.aim.seconds.map(AgentAim.time) == AgentAim.time(vector.seconds))
        // Only the paused viewer showing the mark's clip in its After state takes the picture again: Before sends text.
        var otherClip = project
        otherClip.edits.activeClipId = "another-clip"
        for other in [AgentChatViewModel.MarkViewer(project: otherClip, paused: true, showsAfter: true), .init(project: nil, paused: true, showsAfter: true),
                      .init(project: project, paused: false, showsAfter: true), .init(project: project, paused: true, showsAfter: false)] {
            #expect(AgentChatViewModel.viewerPlacement(mark, viewer: other) == nil)
        }
    }

    @Test func markCutBeforeItsPictureIsTakenGetsNoPicture() async throws {
        struct Cut: Decodable { let clipId: String; let startWordId: String }
        struct Replay: Decodable { let request: AgentTurn.Request; let cut: Cut }
        let replay = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: SharedResources.locate().root
            .appendingPathComponent("fixtures/agent-chat/replays/mark.json")))
        let editor = try open()
        defer { editor.close() }
        let mark = try #require(replay.request.aim)
        var project = editor.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == replay.cut.clipId })
        project.edits.clips[index].startWordId = replay.cut.startWordId
        editor.replace(project, name: "Trim the opening")
        // The session drops a cut mark and says so; the picture path must not stand in its stale place.
        #expect(await editor.agentChat.markedImage(mark) == nil)
        #expect(editor.agentChat.notice != AgentChatViewModel.pictureUnavailableNotice)
    }

    @Test func restoredMarkOnAnotherClipSendsItsPositionAndSaysSo() async throws {
        let connector = ScriptedConnector(replies: [.object(["say": .string("Blurred it."), "calls": .array([]), "done": .bool(true)])])
        await connector.setImageSupport(true)
        let recording = try SharedResources.locate().root.appendingPathComponent("fixtures/media/fillers-chirp.mp4")
        let editor = try open(connector, recording: recording)
        defer { editor.close() }
        let chat = editor.agentChat
        let other = try #require(editor.project.edits.clips.first { $0.id != editor.renderedActiveClipID })
        // As after Ask again: no capture from this session, and the viewer shows another clip. The recording is there, but
        // its raw frame would skip the clip's crop, blur and look, so Claude gets the mark's position (ADR-R48).
        chat.aim = try #require(AgentAim.mark(other.id, seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)), project: editor.project))
        await chat.send("Blur this.")
        let sent = try #require(await connector.requests.first)
        #expect(sent.images.isEmpty)
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
    }

    /// #114 YM1: the picture warning is about its mark wherever its frame is placed. An edit before the mark re-places it,
    /// and the warning stays.
    @Test func aPictureWarningStaysWhenAnEditBeforeTheMarkRePlacesIt() async throws {
        let connector = ScriptedConnector(replies: [.object(["say": .string("Blurred it."), "calls": .array([]), "done": .bool(true)])])
        await connector.setImageSupport(true)
        let recording = try SharedResources.locate().root.appendingPathComponent("fixtures/media/fillers-chirp.mp4")
        let editor = try open(connector, recording: recording)
        defer { editor.close() }
        let chat = editor.agentChat
        let other = try #require(editor.project.edits.clips.first { $0.id != editor.renderedActiveClipID })
        chat.aim = try #require(AgentAim.mark(other.id, seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)), project: editor.project))
        await chat.send("Blur this.")
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
        let before = try #require(chat.aim)
        let ids = try #require(editor.project.transcript?.words.map(\.id))
        let start = try #require(ids.firstIndex(of: other.startWordId))
        var next = editor.project
        next.edits.cutWordIds.append(ids[start + 1])
        _ = try #require(editor.replace(next, name: "Cut a word before the mark"))
        let after = try #require(chat.aim)
        #expect(after.isSameMark(before) && after != before, "\(after)")
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
    }

    /// #114 F3: a reset notice is about the clip the composer fell back to. Switching to Full Take moves the aim, so the
    /// notice goes.
    @Test func aResetNoticeGoesWhenTheScopeMovesToFullTake() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        var next = editor.project
        next.transcript?.words.removeAll { $0.id == "w12" }
        _ = try #require(editor.replace(next, name: "Remove the word"))
        #expect(chat.notice == "The words you pointed at are gone. Aiming at the clip.")
        #expect(editor.setScope(nil))
        #expect(chat.notice == nil)
    }

    /// #114 H1, decision 1: the picture warning is about the message that went out, not the composer's aim. Picking new words
    /// leaves it; the next send or a successful decision replaces it.
    @Test func aPictureWarningStaysWhenNewWordsArePicked() async throws {
        let connector = ScriptedConnector(replies: [.object(["say": .string("Blurred it."), "calls": .array([]), "done": .bool(true)])])
        await connector.setImageSupport(true)
        let recording = try SharedResources.locate().root.appendingPathComponent("fixtures/media/fillers-chirp.mp4")
        let editor = try open(connector, recording: recording)
        defer { editor.close() }
        let chat = editor.agentChat
        let other = try #require(editor.project.edits.clips.first { $0.id != editor.renderedActiveClipID })
        chat.aim = try #require(AgentAim.mark(other.id, seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)), project: editor.project))
        await chat.send("Blur this.")
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
    }

    /// #114 ZW1: a queued message with a restored mark goes out after the composer moved on to words. Its picture can't be
    /// taken, and the line says so, whatever the composer points at now.
    @Test func aQueuedMarksPictureWarningShowsAfterTheComposerMovedOn() async throws {
        let done = JSONValue.object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [
            { _, model in
                started.yield(())
                for await _ in released { break }
                return .init(object: done, model: model, stop: .complete)
            },
            { _, model in .init(object: done, model: model, stop: .complete) }
        ])
        await connector.setImageSupport(true)
        let recording = try SharedResources.locate().root.appendingPathComponent("fixtures/media/fillers-chirp.mp4")
        let editor = try open(connector, recording: recording)
        defer { editor.close() }
        let chat = editor.agentChat
        let other = try #require(editor.project.edits.clips.first { $0.id != editor.renderedActiveClipID })
        let sending = Task { await chat.send("Tidy this clip.") }
        for await _ in entered { break }
        // As after Ask again on a turn whose mark is on another clip. r16 (#112): another clip runs in parallel, so the
        // message starts while the composer moves on.
        chat.aim = try #require(AgentAim.mark(other.id, seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)), project: editor.project))
        await chat.send("Blur this.")
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        release.yield(())
        await sending.value
        await chat.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.images.isEmpty == true)
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
    }

    /// r17 (R9, P6): a quoted marked message whose frame was cut since goes out through Edit as the clip aim, and the line
    /// that says so stays after the send: the earlier line is cleared before the project syncs, as on main.
    @Test(.timeLimit(.minutes(5))) func aQuotedStaleMarkSentThroughEditKeepsItsResetLine() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let clipID = try #require(editor.renderedActiveClipID)
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let mark = try #require(AgentAim.mark(clipID, seconds: 1, shape: shape, project: editor.project))
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        chat.aim = mark
        await chat.send("Blur this.", steer: true)
        chat.clearAim()
        chat.stop()
        release.yield(())
        release.finish()
        await running.value
        await chat.waitUntilIdle()
        let row = try #require(chat.quote.first { $0.request.text == "Blur this." })
        #expect(row.request.aim?.kind == .mark)
        // The marked frame is cut while the message waits in the quote.
        var project = editor.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == clipID })
        let source = try #require(mark.sourceSeconds)
        project.edits.clips[index].startWordId = try #require(editor.words.first { $0.start > source + 0.5 }).id
        _ = try #require(editor.replace(project, name: "Trim the opening"))
        #expect(chat.editQuoted(key: row.key))
        #expect(await chat.send(chat.draft))
        #expect(chat.notice == AgentChatViewModel.markCutNotice)
        await chat.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.images.isEmpty == true)
    }

    /// #114 ZM1: the mark-cut reset is about the composer's mark as it was. Once the creator marks again, the reset is gone
    /// for good: clearing the new mark doesn't bring it back.
    @Test func aMarkCutResetNeverComesBackOnceTheCreatorMarksAgain() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        let clipID = try #require(editor.renderedActiveClipID)
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let mark = try #require(AgentAim.mark(clipID, seconds: 1, shape: shape, project: editor.project))
        chat.aim = mark
        var project = editor.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == clipID })
        let source = try #require(mark.sourceSeconds)
        project.edits.clips[index].startWordId = try #require(editor.words.first { $0.start > source + 0.5 }).id
        _ = try #require(editor.replace(project, name: "Trim the opening"))
        #expect(chat.aim == nil)
        #expect(chat.notice == AgentChatViewModel.markCutNotice)
        chat.aim = try #require(AgentAim.mark(clipID, seconds: 1, shape: shape, project: editor.project))
        #expect(chat.notice == nil)
        chat.clearAim()
        #expect(chat.notice == nil)
    }

    /// #114 ZM1: the missing-words reset goes once the composer points elsewhere, at other words or a moment, and never comes
    /// back when that aim is cleared.
    @Test(arguments: [false, true])
    func aMissingWordsResetNeverComesBackOnceTheAimMoved(atAMoment: Bool) throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        var next = editor.project
        next.transcript?.words.removeAll { $0.id == "w12" }
        _ = try #require(editor.replace(next, name: "Remove the word"))
        #expect(chat.notice == "The words you pointed at are gone. Aiming at the clip.")
        chat.aim = atAMoment ? .moment(editor.renderedActiveClipID, seconds: 1) : try #require(editor.chatWordAim(["w13"]))
        #expect(chat.notice == nil)
        chat.clearAim()
        #expect(chat.notice == nil)
    }

    /// #114 H5: words removed after the scope moved to Full Take leave the composer aiming at the full take, and the reset
    /// says so.
    @Test func aResetInFullTakeNamesTheFullTake() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        #expect(editor.setScope(nil))
        #expect(chat.aim?.kind == .words)
        var next = editor.project
        next.transcript?.words.removeAll { $0.id == "w12" }
        _ = try #require(editor.replace(next, name: "Remove the word"))
        #expect(chat.notice == "The words you pointed at are gone. Aiming at the full take.")
    }

    /// #114 H2: a reset belongs to its project. Reverting the document to a different project on the same scope doesn't
    /// show it there.
    @Test func aResetStaysWithItsProjectWhenTheDocumentChanges() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        #expect(editor.setScope(nil))
        var next = editor.project
        next.transcript?.words.removeAll { $0.id == "w12" }
        _ = try #require(editor.replace(next, name: "Remove the word"))
        #expect(chat.notice != nil)
        var replacement = editor.project
        let oldID = replacement.id
        replacement.id = UUID().uuidString
        editor.document.replaceProject(replacement)
        editor.reloadFromDocument(previousProjectID: oldID)
        #expect(editor.project.id == replacement.id && editor.project.edits.activeClipId == nil)
        #expect(chat.notice == nil)
    }

    #if DEBUG
    @Test(.timeLimit(.minutes(2))) func restoredMarkOnThePausedActiveClipSendsTheViewersPicture() async throws {
        let connector = ScriptedConnector(replies: [.object(["say": .string("Blurred it."), "calls": .array([]), "done": .bool(true)])])
        await connector.setImageSupport(true)
        let editor = try await openWithViewer(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        // As after Ask again on the clip the paused viewer shows: the viewer's composition draws the picture again.
        chat.aim = try #require(AgentAim.mark("scope", seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)), project: editor.project))
        await chat.send("Blur this.")
        let sent = try #require(await connector.requests.first)
        #expect(sent.images.count == 1)
        #expect(sent.images.first?.label == "Marked frame at 0:01")
        #expect(chat.notice != AgentChatViewModel.pictureUnavailableNotice)
    }

    @Test func moreMarkedSteersThanPicturesSaySoInTheComposer() async throws {
        let read = JSONValue.object(["tool": .string("read_clips"), "args": .object([:])])
        let readStep = JSONValue.object(["say": .string("Reading the clip."), "calls": .array([read]), "done": .bool(false)])
        let doneStep = JSONValue.object(["say": .string("Blurred the marked parts."), "calls": .array([]), "done": .bool(true)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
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
        // The paused viewer shows the marks' clip, so each mark's picture can be taken again at Send.
        let editor = try await openWithViewer(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let clipID = try #require(editor.renderedActiveClipID)
        let sending = Task { await chat.send("Tidy this clip.") }
        for await _ in entered { break }
        for index in 1...(AgentChatSession.maxMarkPictures + 1) {
            let shape = FrameMark.box(.init(x: 0.1 * Double(index), y: 0.25, width: 0.2, height: 0.25))
            chat.aim = try #require(AgentAim.mark(clipID, seconds: 1, shape: shape, project: editor.project))
            await chat.send("And this one.", steer: true)
        }
        release.yield(())
        await sending.value
        #expect(await connector.requests.last?.images.count == AgentChatSession.maxMarkPictures)
        #expect(chat.notice == AgentChatViewModel.picturesCappedNotice(pictures: 3, positions: 1))
        #expect(chat.notice == "3 pictures went with those messages, so Claude gets the other mark’s position.")
    }
    #endif

    @Test func markOverlayFollowsTheViewerMapping() throws {
        let editor = try open()
        defer { editor.close() }
        let clip = editor.renderedActiveClipID
        let mark = try #require(AgentAim.mark(clip, seconds: 2, shape: .box(.init(x: 0.1, y: 0.4, width: 0.2, height: 0.2)), project: editor.project))
        let time = try #require(mark.seconds)
        let whole = ClipEffect.Rect(x: 0, y: 0, width: 1, height: 1)
        let plain = FrameMarkComposer.shown(mark, clip: clip, time: time, framing: (nil, whole))?.region
        #expect(abs((plain?.x ?? 0) - 0.1) < 1e-9)
        var flipped = ProjectClipControls(clipId: clip ?? "")
        flipped.flipHorizontal = true
        let shown = FrameMarkComposer.shown(mark, clip: clip, time: time, framing: (flipped, whole))?.region
        #expect(abs((shown?.x ?? 0) - 0.7) < 1e-9)
        #expect(FrameMarkComposer.shown(mark, clip: clip, time: time + 1, framing: (flipped, whole)) == nil)
    }

    @Test func restoredMarkWithoutAPictureSendsItsPositionAndUndoes() async throws {
        let connector = ScriptedConnector(replies: [.object(["say": .string("Blurred it."), "calls": .array([]), "done": .bool(true)])])
        await connector.setImageSupport(true)
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        // As after Ask again or a reopened project: the mark has no capture from this session.
        let restored = try #require(AgentAim.mark(editor.renderedActiveClipID, seconds: 1, shape: shape, project: editor.project))
        chat.aim = restored
        await chat.send("Blur this.")
        let request = try #require(await connector.requests.first)
        #expect(request.images.isEmpty)
        #expect(request.instruction.contains("\"kind\":\"mark\"") && request.instruction.contains("\"region\":"))
        #expect(chat.notice == "Picture not available for that message, so Claude gets the mark’s position.")
        chat.aim = restored
        chat.undoMark()
        #expect(chat.currentAim == .clip(editor.renderedActiveClipID))
    }

    /// With Chat hidden, K and X never decide on the card it holds; they work again once Chat shows.
    @Test func hiddenChatIgnoresKeepAndUndoKeys() throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        let chat = editor.agentChat
        let url = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/pending-turn.voxclip")
        var project = editor.project
        project.schemaVersion = 8
        project.agentThread = try ProjectJSON.decode(Data(contentsOf: url)).agentThread
        editor.replace(project, name: "Fixture review rows")
        let row = try #require(chat.reviewRows.first)
        chat.openChangeCard(turnID: row.turnID, changeID: row.change.id, from: .turn)
        let shell = editor.app.shell
        #expect(shell.layout.chatVisible)
        shell.toggleChat(for: editor)
        #expect(!shell.layout.chatVisible)
        #expect(!chat.handleChangeKey("x"))
        #expect(!chat.handleChangeKey("k"))
        #expect(chat.reviewRows.first?.state == row.state)
        shell.toggleChat(for: editor)
        #expect(chat.openChange?.change.id == row.change.id)
        #expect(chat.handleChangeKey("x"))
        #expect(chat.reviewRows.first?.state == .undone)
    }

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
        // A current row names its clip; an older row in this clipless project could not be revised (olderRevisionReason).
        flagged.clipId = "clip-flagged"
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
        #expect(chat.openChange?.change.id == flagged.id)
        #expect(chat.handleChangeKey("down"))
        #expect(chat.openChange?.change.id == chat.safeReviewRows.first?.change.id)
        #expect(chat.handleChangeKey("up"))
        #expect(chat.openChange?.change.id == flagged.id)
        #expect(!chat.handleChangeKey("r", editingText: true))
        #expect(chat.handleChangeKey("r"))
        #expect(chat.aim == .change(row.turnID, change: row.change.id))
        #expect(chat.handleChangeKey("escape"))
        #expect(chat.openChange == nil)
        chat.openChangeCard(turnID: row.turnID, changeID: row.change.id, from: .turn)
        #expect(chat.handleChangeKey("up"))
        #expect(chat.openChange?.change.id == thread.turns[0].changes[0].id)
        #expect(chat.handleChangeKey("down"))
        #expect(chat.openChange?.change.id == flagged.id)
        chat.keepSafeReviewRows()
        #expect(chat.reviewRows.map(\.state) == [.kept, .needsYou])
        #expect(chat.handleChangeKey("k"))
        #expect(chat.openChange == nil)
        #expect(chat.reviewRows.map(\.state) == [.kept, .kept])
    }

    @Test func readOnlyChangeDisablesUndoAndReviseWithTheKeepReason() throws {
        let editor = try open(withThreeTakes: true)
        defer { editor.close() }
        let url = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/pending-turn.voxclip")
        let fixture = try ProjectJSON.decode(Data(contentsOf: url))
        var project = editor.project
        project.schemaVersion = 8
        project.agentThread = fixture.agentThread
        editor.replace(project, name: "Fixture review row")
        let chat = editor.agentChat
        let row = try #require(chat.reviewRows.first)
        chat.openReviewRow(row)
        #expect(chat.undoReason(row.turnID, change: row.change.id) == nil)
        editor.mediaResolved = false
        let reason = try #require(chat.keepCardReason(row))
        #expect(reason == "This project can't be edited.")
        #expect(chat.undoReason(row.turnID, change: row.change.id) == reason)
        #expect(chat.reviseCardReason(row) == reason)
    }

    @Test func olderChangeRowWithoutOneOwningClipDisablesReviseWithAReason() throws {
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat")
        let vector = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtures.appendingPathComponent("change-owner-cases.json")))
        let replay = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtures.appendingPathComponent("replays/review-decisions.json")))
        let editor = try open()
        defer { editor.close() }
        for item in vector[ai: "cases"].aiArray {
            var wire = try #require(replay[ai: "project"].aiObject)
            var edits = try #require(wire["edits"]?.aiObject)
            let removed = Set(item[ai: "remove"].aiArray.compactMap(\.aiString))
            edits["clips"] = .array(((edits["clips"]?.aiArray ?? []) + [vector[ai: "clip"]]).filter { !removed.contains($0[ai: "id"].aiString ?? "") })
            edits["cutWordIds"] = item[ai: "cut"]
            wire["edits"] = .object(edits)
            var turn = try #require(vector[ai: "turn"].aiObject)
            turn["changes"] = .array([.object(["id": .string("t1-c1"), "label": .string("Cut a word."), "undoName": .string("Cut"),
                "state": .string("applied"), "patch": .array([.object(["path": .string("/edits/cutWordIds"), "before": .array([]), "after": item[ai: "cut"]])])])])
            wire["agentThread"] = .object(["id": .string("thread"), "mode": .string("propose"), "turns": .array([.object(turn)])])
            wire["schemaVersion"] = .number(8)
            editor.replace(try ProjectJSON.decode(JSONEncoder().encode(JSONValue.object(wire))), name: "Fixture older row")
            let row = try #require(editor.agentChat.reviewRows.first { $0.change.id == "t1-c1" })
            let expected: String? = item[ai: "owner"].aiString == nil ? vector[ai: "reason"].aiString : nil
            #expect(editor.agentChat.reviseCardReason(row) == expected, "\(item[ai: "name"].aiString ?? "")")
        }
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
        let request = AgentTurn.Request(text: "Cut an aside", context: [])
        let turn = AgentTurn(id: "fixture", kind: .agent, createdAt: Date(), request: request,
                             connector: "fixture", model: "fixture", state: .pending, changes: [change])
        let proposed = try AgentTurns.record(turn, in: after, threadId: "fixture")
        editor.replace(proposed, name: "Chat proposal", fromAgentChat: true)
        editor.showsCuts = false
        let timeline = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == timeline })
        let join = timeline.mapTime(word.start)
        try #require(join > 0 && join < word.start)
        let scroll = editor.scopeScrollRevision

        let chat = editor.agentChat
        chat.openTimelineChange(change.id)
        #expect(chat.openChange?.change.id == change.id)

        #expect(editor.agentChat.proposalFocus?.time == join)
        #expect(await TestDeadline.until(timeout: .seconds(2)) { abs(editor.preview.editedTime - join) < 0.001 })
        #expect(editor.selectedWordIDs == [word.id])
        #expect(editor.scopeScrollRevision > scroll)
        #expect(editor.outlineScrollWordID == word.id)
        #expect(chat.handleChangeKey("\\"))
        #expect(editor.agentPreviewMode == .before)
        #expect(try editor.agentBeforeSnapshot().project.edits.cutWordIds == before.edits.cutWordIds)
        #expect(chat.handleChangeKey("\\"))
        #expect(editor.agentPreviewMode == .proposed)
        #expect(editor.project.edits.cutWordIds == after.edits.cutWordIds)
        #expect(chat.handleChangeKey("x"))
        #expect(editor.project.edits.cutWordIds == before.edits.cutWordIds)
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

    #if DEBUG
    /// An editor on a synthetic 8 s recording with the real viewer loaded and paused on clip "scope".
    private func openWithViewer(_ connector: ScriptedConnector) async throws -> EditorModel {
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let project = try await PreviewFailureStageTests.project(source: PreviewFailureStageTests.source())
        let editor = try await PreviewFailureStageTests.editor(project, preview: PreviewPlayerController(), app: app)
        app.set("llm.connector", .string(connector.id.rawValue))
        await editor.updatePreview(load: true)
        return editor
    }
    #endif

    private func open(_ connector: ScriptedConnector? = nil, withThreeTakes: Bool = false, thin: Bool = false, syntheticWords: Bool = false,
                      recording: URL? = nil, savedThread: AgentThread? = nil, demo: Bool = true,
                      adjusting adjust: (inout Project) throws -> Void = { _ in }) throws -> EditorModel {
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
        if let recording { project.media.source.absolutePath = recording.path }
        try adjust(&project)
        if let savedThread { project.agentThread = savedThread }
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: demo), app: app, preview: DemoPreviewEngine())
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
        #expect(chat.chips.filter { $0.id.hasPrefix("shape-") }.count == 5)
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

    @Test func endpointStatusFollowsModelAndResolvedServer() async throws {
        let connector = ScriptedConnector(id: .lmstudio, script: [], availability: { .noModels })
        let editor = try open(connector)
        defer { editor.close() }
        let app = editor.app
        let chat = editor.agentChat
        let provider = try #require(chat.provider)
        app.set("llm.model.lmstudio", .string("lantern"))
        _ = await app.connectorStatus(provider)
        #expect(chat.connectorDisabledReason != nil)
        app.set("llm.baseUrl.lmstudio", .string(try #require(provider.baseUrl)))
        #expect(chat.connectorDisabledReason != nil)
        app.set("llm.model.lmstudio", .string("copper"))
        #expect(chat.connectorDisabledReason == nil)
        _ = await app.connectorStatus(provider)
        app.set("llm.baseUrl.lmstudio", .string("http://localhost:4321"))
        #expect(chat.connectorDisabledReason == nil)
        #expect(chat.providerReason(provider) == nil)
    }

    enum ProbeChange: CaseIterable { case unchanged, switched, returned, returnedWithoutProbe }

    @Test(arguments: [ConnectorID.lmstudio, .claudeCode], ProbeChange.allCases)
    func endpointProbeFinishingLastCannotReplaceNewerResult(_ id: ConnectorID, change: ProbeChange) async throws {
        let started = ParallelGate(), finish = ParallelGate()
        let slow = ScriptedConnector(id: id, script: [], availability: {
            started.open()
            await finish.wait()
            return .unavailable(reason: "Earlier failure")
        })
        let editor = try open(slow)
        defer { editor.close() }
        let app = editor.app
        let chat = editor.agentChat
        let provider = try #require(chat.provider)
        let key = id == .lmstudio ? "llm.baseUrl.lmstudio" : "llm.cliPath.claude-code"
        let first = id == .lmstudio ? "http://localhost:4321" : "/fixture/a"
        let second = id == .lmstudio ? "http://localhost:4322" : "/fixture/b"
        if id == .lmstudio { app.set("llm.model.lmstudio", .string("lantern")) }
        app.set(key, .string(first))
        let earlier = Task { await app.connectorStatus(provider) }
        await started.wait()
        if change != .unchanged { app.set(key, .string(second)) }
        if change == .returned || change == .returnedWithoutProbe { app.set(key, .string(first)) }
        if change != .returnedWithoutProbe {
            let newer = await app.connectorStatus(provider, using: ScriptedConnector(id: id, replies: []))
            #expect(newer == .ready)
        }
        finish.open()
        #expect(await earlier.value == nil)
        #expect(chat.connectorDisabledReason == nil)
    }

    @Test func endpointCancelledProbeLeavesReadyStatusAlone() async throws {
        let started = ParallelGate(), finish = ParallelGate()
        let slow = ScriptedConnector(id: .lmstudio, script: [], availability: {
            started.open()
            await finish.wait()
            return .unavailable(reason: "")
        })
        let editor = try open(slow)
        defer { editor.close() }
        editor.app.set("llm.model.lmstudio", .string("lantern"))
        let provider = try #require(editor.agentChat.provider)
        _ = await editor.app.connectorStatus(provider, using: ScriptedConnector(id: .lmstudio, replies: []))
        let probe = Task { await editor.app.connectorStatus(provider) }
        await started.wait()
        probe.cancel()
        finish.open()
        #expect(await probe.value == nil)
        #expect(editor.app.detectedConnectorStatus[provider.id] == .ready)
        #expect(editor.agentChat.connectorDisabledReason == nil)
    }

    @Test func endpointLateRefusalDoesNotBlockReplacementServer() async throws {
        let started = ParallelGate(), finish = ParallelGate()
        let slow = ScriptedConnector(id: .lmstudio, script: [], availability: {
            started.open()
            await finish.wait()
            return .notRunning(url: "http://localhost:4321")
        })
        let editor = try open(slow)
        defer { editor.close() }
        let chat = editor.agentChat
        let provider = try #require(chat.provider)
        editor.app.set("llm.model.lmstudio", .string("lantern"))
        editor.app.set("llm.baseUrl.lmstudio", .string("http://localhost:4321"))
        chat.draft = "Trim the opening"
        let sending = Task { await chat.submitDraft() }
        await started.wait()
        editor.app.set("llm.baseUrl.lmstudio", .string("http://localhost:4322"))
        _ = await editor.app.connectorStatus(provider, using: ScriptedConnector(id: .lmstudio, replies: []))
        finish.open()
        await sending.value
        #expect(chat.connectorDisabledReason == nil)
        #expect(chat.status == .idle)
    }

    @Test func endpointSettingsTestClearsRefusalAndFirstSendKeepsDraft() async throws {
        let down = ScriptedConnector(id: .lmstudio, script: [], availability: { .notRunning(url: "http://localhost:4321") })
        let editor = try open(down)
        defer { editor.close() }
        let chat = editor.agentChat
        let provider = try #require(chat.provider)
        editor.app.set("llm.model.lmstudio", .string("lantern"))
        let ready = ScriptedConnector(id: .lmstudio, replies: [.object(["ok": .bool(true), "echo": .string("voxclip")])])
        _ = await editor.app.connectorStatus(provider, using: ready)
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        chat.attach(captions)
        chat.draft = "  Trim the opening  "
        await chat.submitDraft()
        #expect(chat.connectorDisabledReason != nil)
        #expect(chat.draft == "  Trim the opening  ")
        #expect(chat.attachments == [captions])
        #expect(chat.quote.isEmpty)
        editor.app.connectorOverride = { _ in ready }
        #expect(await testProvider(provider, app: editor.app).hasPrefix("Works"))
        #expect(chat.connectorDisabledReason == nil)
        #expect(chat.draftReason == nil)
        #expect(chat.status == .idle)
    }

    @Test func localServerWithNoSelectedModelKeepsTheDraftAndSendsNothing() async throws {
        let connector = ScriptedConnector(id: .lmstudio, replies: [.object(["say": .string("Ready"), "calls": .array([]), "done": .bool(true)])])
        let editor = try open(connector)
        defer { editor.close() }
        editor.app.detectedConnectorStatus[ConnectorID.lmstudio.rawValue] = .ready
        editor.agentChat.draft = "Tighten the opening"
        #expect(editor.agentChat.disabledReason == "Choose a model for LM Studio in Settings › AI.")

        await editor.agentChat.submitDraft()

        #expect(editor.agentChat.draft == "Tighten the opening")
        #expect(await connector.requests.isEmpty)
        #expect(editor.project.agentThread?.turns.isEmpty ?? true)
        editor.app.set("llm.model.lmstudio", .string("local-chat"))
        #expect(editor.agentChat.disabledReason != "Choose a model for LM Studio in Settings › AI.")
    }

    @Test func blankLocalModelBlocksSendBeforeTheFirstProbeAnswers() async throws {
        let connector = ScriptedConnector(id: .lmstudio, replies: [.object(["say": .string("Ready"), "calls": .array([]), "done": .bool(true)])])
        let editor = try open(connector)
        defer { editor.close() }
        #expect(editor.app.detectedConnectorStatus[ConnectorID.lmstudio.rawValue] == nil)
        editor.agentChat.draft = "Tighten the opening"
        #expect(editor.agentChat.disabledReason == "Choose a model for LM Studio in Settings › AI.")

        await editor.agentChat.submitDraft()

        #expect(editor.agentChat.draft == "Tighten the opening")
        #expect(await connector.requests.isEmpty)
        #expect(editor.project.agentThread?.turns.isEmpty ?? true)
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
    @Test(.timeLimit(.minutes(3))) func aProjectSwitchDoesNotStopChat() async throws {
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
        #expect(chips.first { $0.id == "shape-story" }?.label == "Story · story-clip")
        #expect(chips.first { $0.id == "shape-showreel" }?.label == "Showreel · showreel")
        #expect(chips.first { $0.id == "shape-single" }?.label == "Single stretch · single-stretch")
        #expect(chips.allSatisfy { !$0.enabled && $0.reason?.hasPrefix("Choose an AI") == true })

        editor.app.connectorOverride = { _ in connector }
        editor.app.set("llm.connector", .string(connector.id.rawValue))
        let story = try #require(chat.chips.first { $0.id == "shape-story" })
        #expect(story.enabled)
        await chat.useChip(story)
        #expect(chat.turns.last?.request.text == "Make a story from the whole take")
        #expect(chat.turns.last?.request.skill?.name == "story-clip")
        #expect(chat.turns.last?.request.skill?.text.contains("Use a transition only where time or place changes between parts.") == true)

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

    /// #114 QM1: the running turn's own mark, cut between its steps, goes out with its clip on the next step, and the line
    /// says a message went with its clip without calling it queued.
    @Test func aTurnsOwnMarkCutBetweenStepsSaysAMessageWentWithItsClip() async throws {
        let readStep = reply([call("read_clips", [:])], done: false)
        let doneStep = reply([])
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
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let clipID = try #require(editor.renderedActiveClipID)
        let mark = try #require(AgentAim.mark(clipID, seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)), project: editor.project))
        let sending = Task { await chat.send("Blur this.", aim: mark) }
        for await _ in entered { break }
        var project = editor.project
        let index = try #require(project.edits.clips.firstIndex { $0.id == clipID })
        let source = try #require(mark.sourceSeconds)
        project.edits.clips[index].startWordId = try #require(editor.words.first { $0.start > source + 0.5 }).id
        editor.replace(project, name: "Trim the opening")
        chat.syncProject()
        release.yield(())
        await sending.value
        #expect(await connector.requests.count == 2)
        #expect(chat.notice == "A message’s marked frame was cut, so it went out with its clip.")
    }

    enum ChatDecision: Sendable, CaseIterable {
        case clipKeep, keepAll, turnKeep, sidebarKeep, clipUndo, dismiss, rowAction, mode, keptClipUndo, findClipsKeep
    }

    /// #114 I5, J4: every successful chat decision retires the request notice posted before it: a clip card's Keep and Undo,
    /// Keep All, a turn's Keep, Keep and Dismiss on the chat clip from the sidebar, the Clip menu or the clip bar (all
    /// `EditorModel.keep` and `dismiss`), and a mode change. Keep All and Export is in ExportJobTests. A row's Rewrite,
    /// Export or Make it postable keeps only a suggestion first; a chat clip is already a kept row, so a row action on it
    /// decides nothing and the line stays. #114 K4, OM1: a clip card's Undo on a clip already kept, and Keep on a Find Clips
    /// card in the chat, are decisions too. Every decision keeps the quote.
    @Test(arguments: ChatDecision.allCases)
    func everyDecisionRetiresTheRequestNoticeBeforeIt(_ decision: ChatDecision) async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("First", word: 14), proposal("Second", word: 9)])]), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.clipCards(for: turn).first)
        if [.clipKeep, .sidebarKeep, .keptClipUndo].contains(decision) {
            #expect(editor.apply([.setClipSelected(id: card.id, selected: false)], name: "Set up a pending clip"))
        }
        #expect(chat.pendingCount == 1)
        if decision == .keptClipUndo {
            chat.keepClip(try #require(chat.clipCards(for: turn).first))
            #expect(chat.clipCards(for: turn).first?.meta.hasSuffix("Kept") == true)
        }
        if decision == .findClipsKeep {
            var next = editor.project
            next.edits.clips.append(ClipRange(id: "found", startWordId: editor.words[1].id, endWordId: editor.words[3].id,
                                              title: "Found", origin: .ai, selected: false))
            #expect(editor.replace(next, name: "Find clips") != nil)
        }
        // A message with a position-only mark went out before the decision, and an earlier message wasn't sent.
        chat.pictureUnavailable(.clip(editor.renderedActiveClipID))
        #if DEBUG
        chat.quoteForTesting([.init(request: .init(text: "Make it shorter."), reason: AgentChatSession.stoppedBeforeSentReason,
                                    key: "unsent-99", sequence: 99)])
        let quoted: String? = AgentChatSession.notSentNotice(["Make it shorter."])
        #else
        let quoted: String? = nil
        #endif
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
        #expect(chat.quoteNotice == quoted)
        switch decision {
        case .clipKeep: chat.keepClip(try #require(chat.clipCards(for: turn).first))
        case .sidebarKeep: editor.keep(card.id)
        case .clipUndo: chat.undoClip(try #require(chat.clipCards(for: turn).first))
        case .dismiss: editor.dismiss(card.id)
        case .rowAction:
            #expect(!editor.isSuggestion(card.id))
            #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
            return
        case .mode: chat.setMode(.claude)
        case .keptClipUndo:
            let undo = UndoManager()
            editor.undoManager = undo
            chat.undoClip(try #require(chat.clipCards(for: turn).first))
            #expect(!editor.project.edits.clips.contains { $0.id == card.id })
            #expect(chat.notice == nil)
            #expect(chat.quoteNotice == quoted)
            // One undo step: undoing it brings the kept clip back.
            undo.undo()
            #expect(editor.project.edits.clips.contains { $0.id == card.id })
            undo.redo()
        case .findClipsKeep:
            let found = try #require(chat.turns.flatMap { chat.clipCards(for: $0) }.first { $0.id == "found" })
            chat.keepClip(found)
        case .keepAll: chat.keepAll()
        case .turnKeep: chat.keep(turn.id)
        }
        switch decision {
        case .clipKeep, .sidebarKeep: #expect(chat.clipCards(for: turn).first?.meta.hasSuffix("Kept") == true)
        case .clipUndo, .dismiss: #expect(!editor.project.edits.clips.contains { $0.id == card.id })
        case .mode: #expect(chat.mode == .claude)
        case .keptClipUndo: #expect(!editor.project.edits.clips.contains { $0.id == card.id })
        case .findClipsKeep: #expect(editor.project.edits.clips.contains { $0.id == "found" && $0.selected })
        default: #expect(chat.pendingCount == 0)
        }
        #expect(chat.notice == nil)
        #expect(chat.quoteNotice == quoted)
    }

    /// #114 K5: Remove and Dismiss on a clip the chat still proposes are the chat's decisions, so they wait while a turn can
    /// publish: refused with the reason during the next request's check and while it runs, the clip stays. Once the turn
    /// ends they work, and retire the line from before them.
    @Test func removingAPendingChatClipWaitsForTheTurn() async throws {
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        let (running, runStarted) = AsyncStream<Void>.makeStream()
        let (ran, finishRun) = AsyncStream<Void>.makeStream()
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let checks = Count()
        let proposals = reply([proposal("First", word: 14), proposal("Second", word: 9)])
        let editor = try open(ScriptedConnector(script: [
            { _, model in RawCompletion(object: proposals, model: model, stop: .complete) },
            { _, model in
                runStarted.yield(())
                for await _ in ran { break }
                return RawCompletion(object: Self.doneReply, model: model, stop: .complete)
            }
        ], availability: {
            guard checks.next() == 2 else { return .ready }
            checkStarted.yield(())
            for await _ in checked { break }
            return .ready
        }), syntheticWords: true)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make two clips")
        let turn = try #require(chat.turns.last)
        let cards = chat.clipCards(for: turn)
        let first = try #require(cards.first?.id)
        let second = try #require(cards.last?.id)
        #expect(first != second)
        func refused() {
            let reason = "Stop the running turn to change this proposal."
            #expect(editor.chatDecisionReason(first) == reason)
            #if DEBUG
            editor.announcements = []
            #endif
            editor.removeClip(first)
            editor.dismiss(second)
            editor.keep(second)
            #if DEBUG
            // A refused decision says why (#114 NM2).
            #expect(editor.announcements == [reason, reason, reason])
            #endif
            #expect(editor.project.edits.clips.contains { $0.id == first })
            #expect(editor.project.edits.clips.contains { $0.id == second })
        }
        let sending = Task { await chat.send("Read the clips") }
        for await _ in checking { break }
        refused()
        finishCheck.yield(())
        finishCheck.finish()
        for await _ in running { break }
        refused()
        finishRun.yield(())
        finishRun.finish()
        await sending.value
        #expect(editor.chatDecisionReason(first) == nil)
        chat.pictureUnavailable(.clip(editor.renderedActiveClipID))
        editor.removeClip(first)
        #expect(chat.notice == nil)
        chat.pictureUnavailable(.clip(editor.renderedActiveClipID))
        editor.dismiss(second)
        #expect(chat.notice == nil)
        #expect(!editor.project.edits.clips.contains { $0.id == first || $0.id == second })
    }

    #if DEBUG
    /// #114 RM2: the bare Delete key on a pending chat clip's Explorer row reaches Remove while a turn runs, so the refusal
    /// says why. The Clip menu still shows Remove Clip disabled, with the reason as its tooltip.
    @Test func theDeleteKeySaysWhyAPendingChatClipStays() async throws {
        let (running, runStarted) = AsyncStream<Void>.makeStream()
        let (ran, finishRun) = AsyncStream<Void>.makeStream()
        let proposals = reply([proposal("First", word: 14)])
        let seed = try open(ScriptedConnector(script: [
            { _, model in RawCompletion(object: proposals, model: model, stop: .complete) },
            { _, model in
                runStarted.yield(())
                for await _ in ran { break }
                return RawCompletion(object: Self.doneReply, model: model, stop: .complete)
            }
        ]), syntheticWords: true)
        _ = NSApplication.shared
        let shell = WorkspaceShell(app: seed.app)
        await shell.attachForTesting(seed.document, selection: .fullTake, preview: DemoPreviewEngine())
        let editor = try #require(shell.editor)
        defer { editor.close(); seed.close() }
        editor.mediaResolved = true; editor.refresh()
        let controller = MainWindowController(shell: shell)
        defer { controller.window?.close() }
        shell.app.shell = shell
        let delegate = AppDelegate(model: shell.app)
        delegate.commandWindowForTesting = controller.window
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let turn = try #require(chat.turns.last)
        let clip = try #require(chat.clipCards(for: turn).first?.id)
        shell.choose(.clip(clip))
        editor.focusedPane = .sidebar
        let action = NSSelectorFromString("performEditorCommand:")
        let delete = String(UnicodeScalar(NSDeleteCharacter)!)
        let item = NSMenuItem(title: "Remove Clip", action: action, keyEquivalent: delete)
        item.keyEquivalentModifierMask = []
        item.tag = 44
        let sending = Task { await chat.send("Read the clips") }
        defer { delegate.commandEventForTesting = nil; finishRun.yield(()); finishRun.finish() }
        for await _ in running { break }
        let reason = "Stop the running turn to change this proposal."
        #expect(!delegate.validateMenuItem(item), "the menu shows it disabled")
        #expect(item.toolTip == reason)
        delegate.commandEventForTesting = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: delete, charactersIgnoringModifiers: delete, isARepeat: false, keyCode: 51))
        editor.announcements = []
        #expect(delegate.validateMenuItem(item), "the key reaches Remove")
        _ = delegate.perform(action, with: item)
        #expect(editor.announcements == [reason])
        #expect(editor.project.edits.clips.contains { $0.id == clip })
        delegate.commandEventForTesting = nil
        finishRun.yield(())
        finishRun.finish()
        await sending.value
        #expect(delegate.validateMenuItem(item) && item.toolTip == nil)
    }

    /// #146: Remove Clip (tag 44) only passes key-down validation for its own bare Delete key,
    /// not stale or navigation key-downs like Ctrl-F2, arrows, letters, or Cmd-Delete.
    @Test func removeClipMenuValidationRejectsNonDeleteKeysWhileTurnRuns() async throws {
        let (running, runStarted) = AsyncStream<Void>.makeStream()
        let (ran, finishRun) = AsyncStream<Void>.makeStream()
        let proposals = reply([proposal("First", word: 14)])
        let seed = try open(ScriptedConnector(script: [
            { _, model in RawCompletion(object: proposals, model: model, stop: .complete) },
            { _, model in
                runStarted.yield(())
                for await _ in ran { break }
                return RawCompletion(object: Self.doneReply, model: model, stop: .complete)
            }
        ]), syntheticWords: true)
        _ = NSApplication.shared
        let shell = WorkspaceShell(app: seed.app)
        await shell.attachForTesting(seed.document, selection: .fullTake, preview: DemoPreviewEngine())
        let editor = try #require(shell.editor)
        defer { editor.close(); seed.close() }
        editor.mediaResolved = true; editor.refresh()
        let controller = MainWindowController(shell: shell)
        defer { controller.window?.close() }
        shell.app.shell = shell
        let delegate = AppDelegate(model: shell.app)
        delegate.commandWindowForTesting = controller.window
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let turn = try #require(chat.turns.last)
        let clip = try #require(chat.clipCards(for: turn).first?.id)
        shell.choose(.clip(clip))
        editor.focusedPane = .sidebar
        let action = NSSelectorFromString("performEditorCommand:")
        let delete = String(UnicodeScalar(NSDeleteCharacter)!)
        let item = NSMenuItem(title: "Remove Clip", action: action, keyEquivalent: delete)
        item.keyEquivalentModifierMask = []
        item.tag = 44
        let sending = Task { await chat.send("Read the clips") }
        defer { delegate.commandEventForTesting = nil; finishRun.yield(()); finishRun.finish() }
        for await _ in running { break }
        let reason = "Stop the running turn to change this proposal."

        let ctrlF2 = String(UnicodeScalar(NSF2FunctionKey)!)
        let downArrow = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let nonDeleteKeys: [(String, NSEvent.ModifierFlags, UInt16, String)] = [
            (ctrlF2, [.control], 120, "Ctrl-F2"),
            (downArrow, [], 125, "Down Arrow"),
            ("a", [], 0, "letter a"),
            (delete, [.command], 51, "Cmd-Delete"),
        ]
        for (chars, mods, code, label) in nonDeleteKeys {
            delegate.commandEventForTesting = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            #expect(!delegate.validateMenuItem(item), "Remove Clip must stay disabled for \(label)")
            #expect(item.toolTip == reason)
        }

        delegate.commandEventForTesting = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: delete, charactersIgnoringModifiers: delete, isARepeat: false, keyCode: 51))
        #expect(delegate.validateMenuItem(item), "bare Delete still reaches Remove")

        delegate.commandEventForTesting = nil
        finishRun.yield(())
        finishRun.finish()
        await sending.value
    }
    #endif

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
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline != nil })
        let before = try #require(editor.preview.installedTimeline)
        let chat = editor.agentChat
        await chat.send("Make a lantern clip")
        let turn = try #require(chat.turns.last)
        let card = try #require(chat.clipCards(for: turn).first)
        #expect(editor.setScope(card.id))
        let edited = try #require(editor.renderTimeline)
        #expect(edited != before)
        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == before })

        chat.playClip(card)

        #expect(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.isPlaying && editor.preview.installedTimeline == edited })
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

        chat.openChangeCard(turnID: turn.id, changeID: turn.changes[0].id, from: .turn)
        chat.stepProposal(1)
        #expect(chat.openChange?.cursor == chat.proposalCursor)
        #expect(chat.proposalBar?.countLabel == "Change 2 of 2")
        #expect(editor.activeClip?.id == second.id)
        #expect(editor.timelineItemSelection == [.part(try #require(second.parts?.first?.id))])
        #expect(chat.proposalFocus?.item == editor.timelineItemSelection.first)

        chat.stepProposal(-1)
        #expect(chat.openChange?.change.id == turn.changes[0].id)
        chat.closeChangeCard()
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
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline != nil })
        let before = try #require(editor.preview.installedTimeline)
        await editor.agentChat.send("Reorder the two passages")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Reordered" })
        let part = try #require(clip.parts?.first)
        let wordIndex = try #require(editor.index(part.startWordId)) + 1
        let target = editor.words[wordIndex]
        #expect(editor.setScope(clip.id))
        let proposed = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == proposed })
        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == before })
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
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == proposed })
        #expect(baseline != proposed)
        let project = editor.project

        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == baseline })
        #expect(editor.agentPreviewMode == .before)
        #expect(editor.project == project)
        editor.setAgentPreviewMode(.proposed)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == proposed })
        #expect(editor.project == project)

        editor.setAgentPreviewMode(.before)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == baseline })
        if keep { chat.keepProposal() } else { chat.undoProposal() }
        let resolved = try #require(editor.renderTimeline)
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == resolved })
        #expect(editor.agentPreviewMode == .proposed)
        #expect(chat.pendingCount == (keep ? 0 : 1))
    }

    @Test func everyUndoConfirmChecksTheConflictAgain() throws {
        let editor = try open()
        defer { editor.close() }
        let basis = editor.project
        let word = try #require(basis.transcript?.words[3].id)
        var proposed = basis
        proposed.edits.corrections[word] = "agent"
        let change = try #require(try AgentTurns.change(from: basis, to: proposed, id: "t1-c1", label: "Correct a word", undoName: "Correct"))
        proposed.schemaVersion = max(proposed.schemaVersion, 8)
        proposed.agentThread = AgentThread(id: "thread", turns: [AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            request: .init(text: "Fix the word."), connector: "fixture", model: "fixture", state: .kept, changes: [change])])
        editor.replace(proposed, name: "Fixture correction")
        func correct(_ text: String) {
            var project = editor.project
            project.edits.corrections[word] = text
            editor.replace(project, name: "Correct word")
        }
        let chat = editor.agentChat
        correct("manual A")
        chat.undo("t1", change: "t1-c1")
        let shown = try #require(chat.undoConfirmation)
        #expect(shown.requiresConfirmation)
        correct("agent")
        chat.applyUndo(shown)
        let clear = try #require(chat.undoConfirmation)
        #expect(!clear.requiresConfirmation)
        correct("manual B")
        chat.applyUndo(clear)
        #expect(editor.project.edits.corrections[word] == "manual B")
        #expect(chat.undoConfirmation?.requiresConfirmation == true)
    }

    @Test func deletedOverlayChangePlaysWhereTheOverlayWas() throws {
        let shared = try SharedResources.locate().root
        let vector = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: shared.appendingPathComponent("fixtures/agent-chat/deleted-item-preview.json")))
        let path = try #require(vector[ai: "project"].aiString)
        var prior = try ContextDemoProject.upgradeToV4(ProjectJSON.decode(Data(contentsOf: shared.appendingPathComponent(path))))
        prior.clipEffects = [try JSONDecoder().decode(ClipEffect.self, from: vector[ai: "effect"].aiEncoded())]
        var after = prior
        after.clipEffects = []
        let change = try #require(try AgentTurns.change(from: prior, to: after, id: "t1-c1", label: "Remove title", undoName: "Remove title"))
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                             request: .init(text: "Remove the title."), connector: "fixture", model: "fixture", summary: "Removed the title.",
                             steps: [], state: .pending, changes: [change], offers: [], events: [])
        after.schemaVersion = 8
        after.agentThread = AgentThread(id: "thread", mode: .propose, turns: [turn])
        let editor = try open()
        defer { editor.close() }
        editor.replace(after, name: "Fixture deleted overlay")
        let at = try #require(vector[ai: "at"].aiDouble), within = try #require(vector[ai: "within"].aiDouble)
        for before in [true, false] {
            let timeline = try RenderCallerInputs.timeline(project: before ? prior : editor.project, clipID: nil)
            let span = editor.changePreviewSpan(ProposalCursor(turnID: "t1", changeID: "t1-c1"), change: change, before: before, on: timeline)
            let mapped = timeline.mapTime(at)
            #expect(span.contains(mapped) && span.lowerBound >= mapped - within, "\(before) \(span)")
        }
    }

    /// A title deleted in clip A, opened from Changes while clip B is active, previews in clip A where the title was.
    @Test func deletedOverlayFromAnotherClipPreviewsInItsOwnClip() throws {
        let shared = try SharedResources.locate().root
        let vector = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: shared.appendingPathComponent("fixtures/agent-chat/deleted-item-preview.json")))
        var prior = try ContextDemoProject.upgradeToV4(ProjectJSON.decode(Data(contentsOf: shared.appendingPathComponent(try #require(vector[ai: "project"].aiString)))))
        var effect = try JSONDecoder().decode(ClipEffect.self, from: vector[ai: "effect"].aiEncoded())
        let at = try #require(vector[ai: "at"].aiDouble), within = try #require(vector[ai: "within"].aiDouble)
        let words = try #require(prior.transcript?.words)
        let owner = try #require(prior.edits.clips.first { clip in
            words.firstIndex { $0.id == clip.startWordId }.map { words[$0].start <= at } == true &&
                words.firstIndex { $0.id == clip.endWordId }.map { words[$0].end >= at } == true
        })
        let other = try #require(prior.edits.clips.last { $0.id != owner.id })
        effect.clipId = owner.id
        prior.clipEffects = [effect]
        var after = prior
        after.clipEffects = []
        var change = try #require(try AgentTurns.change(from: prior, to: after, id: "t1-c1", label: "Remove title", undoName: "Remove title"))
        change.clipId = owner.id
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                             request: .init(text: "Remove the title."), connector: "fixture", model: "fixture", summary: "Removed the title.",
                             steps: [], state: .pending, changes: [change], offers: [], events: [])
        after.schemaVersion = 10
        after.agentThread = AgentThread(id: "thread", mode: .propose, turns: [turn])
        let editor = try open()
        defer { editor.close() }
        editor.replace(after, name: "Fixture deleted overlay in another clip")
        editor.activate(other)
        try #require(editor.activeClip?.id == other.id)

        editor.agentChat.revealProposal(turnID: turn.id, change: change)
        #expect(editor.activeClip?.id == owner.id)
        for before in [true, false] {
            let timeline = try RenderCallerInputs.timeline(project: before ? prior : editor.project, clipID: owner.id)
            let span = editor.changePreviewSpan(ProposalCursor(turnID: turn.id, changeID: change.id), change: change, before: before, on: timeline)
            let mapped = timeline.mapTime(at)
            #expect(span.contains(mapped) && span.lowerBound >= mapped - within, "\(before) \(span)")
        }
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
        try #require(await TestDeadline.until(timeout: TestDeadline.previewInstall) { editor.preview.installedTimeline == timeline })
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

    @Test func pickedSkillSendsTheTextSavedAfterItWasPicked() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        chat.draft = "/stakes"
        chat.pickHighlightedSkill()
        try #require(chat.chosenSkill?.name == "hook")
        let shared = try #require(editor.app.shared?.root)
        let store = SkillEditorStore(shared: shared, data: editor.app.locations.root)
        let shipped = try String(contentsOf: shared.appending(path: "skills/hook/SKILL.md"), encoding: .utf8)
        let header = try #require(shipped.range(of: "\n---\n", range: shipped.index(after: shipped.startIndex)..<shipped.endIndex))
        let body = "Open on the invented crash, then the fix."
        _ = try store.save(String(shipped[..<header.upperBound]) + body + "\n", editing: "hook")
        await chat.submitDraft()
        #expect(chat.turns.last?.request.skill?.name == "hook")
        #expect(chat.turns.last?.request.skill?.text == body)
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
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([]), reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string("claude-sonnet-5-5"))
        let chat = editor.agentChat
        await chat.send("First attempt")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }
        var finished = AgentTurn(id: "previous", createdAt: Date(timeIntervalSince1970: 0),
                                 request: .init(text: "Keep the first invented beat."), connector: ConnectorID.anthropic.rawValue,
                                 model: "claude-sonnet-5-5", summary: "Kept the first invented beat.", state: .kept)
        finished.completedAt = finished.createdAt
        try #require(chat.skillDraftReason(for: finished) != nil)
        #expect(chat.prepareSkillDraft(finished) == nil)
        #expect(approval.estimatedUSD == (Decimal(2) / 100)...(Decimal(6) / 100))
        #expect(await connector.requests.isEmpty)
        await chat.respond(approval, allow: false)
        #expect(await connector.requests.isEmpty)
        // Not Now ends the hold and drops nothing (#112): the queue waits for Run on, and a request sent now is saved behind it.
        #expect(chat.approvalBanner == nil)
        await chat.send("First approved request")
        #expect(chat.approvalBanner == nil)
        #expect(chat.queuedBubbles.map(\.text) == ["First attempt", "First approved request"])
        // Run on checks again: the banner asks, and Allow runs the queue in order.
        let runOn = try #require(chat.queueRunOn)
        chat.resumeQueued(binding: runOn.binding)
        await chat.waitUntilIdle()
        let again = try #require(chat.approvalBanner)
        await chat.respond(again, allow: true)
        await chat.waitUntilIdle()
        #expect(chat.skillDraftReason(for: finished) == nil)
        await chat.send("Second approved request")
        #expect(await connector.requests.count == 3)
        #expect(chat.turns.map(\.request.text) == ["First attempt", "First approved request", "Second approved request"])
    }

    @Test func notNowEndsTheHoldAndTheSavedQueueWaitsForRunOn() async throws {
        let connector = ScriptedConnector(id: .anthropic, replies: [])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("First attempt")
        // The waiting request is an ordinary queued row; the banner carries the approval.
        #expect(chat.approvalBanner != nil)
        #expect(chat.queueRunOn == nil)
        let scope = chat.queuedBubbles.first?.scopeLabel ?? ""
        #expect(chat.queuedBubbles.map(\.statusLabel) == ["Up next"])
        #expect(chat.queuedBubbles.map(\.workingRowLabel) == ["Queued · \(scope)"])

        // Not Now ends the hold (#112): the banner goes, and the saved queue's header names where Run on would run it.
        let approval = try #require(chat.approvalBanner)
        await chat.respond(approval, allow: false)
        #expect(chat.approvalBanner == nil)
        let name = try #require(chat.provider?.shortName)
        #expect(chat.queueRunOn?.header == "Waiting for you to run these on \(name)")
        #expect(chat.queueRunOn?.action == "Run on \(name)")
        #expect(chat.queuedBubbles.map(\.text) == ["First attempt"])

        let waiting = try #require(chat.queuedBubbles.first)
        #expect(chat.removeQueued(id: waiting.id))
        #expect(chat.queueRunOn == nil)
        #expect(chat.queuedBubbles.isEmpty)
        #expect(await connector.requests.isEmpty)
    }

    @Test func aHeldQueueLeavesThePickerFreeAndAStaleRunOnIsRefused() async throws {
        let keyed = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
        let seat = ScriptedConnector(id: .codex, replies: [reply([]), reply([])])
        let editor = try open(keyed)
        defer { editor.close() }
        editor.app.connectorOverride = { $0 == ConnectorID.codex.rawValue ? seat : keyed }
        let chat = editor.agentChat
        await chat.send("First attempt")
        let approval = try #require(chat.approvalBanner)
        await chat.respond(approval, allow: false)
        // Held work isn't busy (#112): the picker stays free.
        #expect(chat.agentChangeReason == nil)
        let stale = try #require(chat.queueRunOn)
        let replacement = try #require(chat.providers.first { $0.id == ConnectorID.codex.rawValue })
        #expect(chat.providerReason(replacement) == nil)
        chat.selectProvider(replacement)
        #expect(chat.queueRunOn?.action == "Run on Codex")

        // A Run on that still names the old agent is refused, says why, and sends nothing.
        chat.resumeQueued(binding: stale.binding)
        #expect(chat.notice == AgentChatSession.agentChangedReason)
        #expect(chat.needsResumeQueued)
        await chat.send("Second attempt")
        #expect(chat.queuedBubbles.map(\.text) == ["First attempt", "Second attempt"])

        // The header's own Run on runs the saved queue on the agent it names, each request checked there first.
        let runOn = try #require(chat.queueRunOn)
        chat.resumeQueued(binding: runOn.binding)
        await chat.waitUntilIdle()
        #expect(await keyed.requests.isEmpty)
        #expect(await seat.requests.count == 2)
        #expect(chat.turns.map(\.request.text) == ["First attempt", "Second attempt"])
        #expect(chat.queueRunOn == nil)
    }

    /// r16: a question ends its turn (#114), so it keeps no agent. A Settings change while it is open applies at once, and
    /// the answer goes to the new agent carrying the question.
    @Test func aSettingsChangeWhileAQuestionIsOpenSendsItsAnswerToTheNewAgent() async throws {
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let old = ScriptedConnector(replies: [asking])
        let new = ScriptedConnector(id: .codex, replies: [reply([]), reply([])])
        let editor = try open(old)
        defer { editor.close() }
        editor.app.connectorOverride = { $0 == ConnectorID.codex.rawValue ? new : old }
        let chat = editor.agentChat
        await chat.send("Tighten the open clip")
        let question = try #require(chat.openQuestions.first)

        editor.app.set("llm.connector", .string(ConnectorID.codex.rawValue))
        #expect(chat.shownProvider?.id == ConnectorID.codex.rawValue)
        #expect(await chat.answer("Crisp", to: question.turn))
        await chat.waitUntilIdle()
        #expect(await old.requests.count == 1)
        #expect(await new.requests.first?.instruction.contains("You asked: \u{201C}Pick a tone\u{201D} My answer: Crisp") == true)
        #expect(chat.openQuestions.isEmpty)

        await chat.send("Trim the pause")
        await chat.waitUntilIdle()
        #expect(await new.requests.count == 2)
        #expect(await old.requests.count == 1)
    }

    @Test func aSettingsChangeWhileBusyAppliesAtTheNextIdleEdge() async throws {
        actor Gate {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
            func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
        }
        let gate = Gate()
        let done = reply([])
        let old = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let new = ScriptedConnector(id: .codex, replies: [reply([])])
        let editor = try open(old)
        defer { editor.close() }
        editor.app.connectorOverride = { $0 == ConnectorID.codex.rawValue ? new : old }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the open clip") }
        let deadline = ContinuousClock.now + .seconds(10)
        while await old.requests.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(chat.isRunning && chat.busy)

        // While busy the picker waits, and the labels and gates read the pinned agent, whatever Settings says now.
        let codex = try #require(chat.providers.first { $0.id == ConnectorID.codex.rawValue })
        #expect(chat.providerReason(codex) == AgentChatViewModel.agentRunningReason)
        editor.app.set("llm.connector", .string(ConnectorID.codex.rawValue))
        #expect(chat.shownProvider?.id == ConnectorID.claudeCode.rawValue)
        #expect(chat.agentLabel.hasPrefix(chat.shownProvider?.choiceName ?? "-"))
        #expect(chat.disabledReason == nil)
        // A follow-up sent now joins the busy period on the agent it began with.
        await chat.send("Trim the pause")
        await gate.open()
        await running.value
        await chat.waitUntilIdle()
        #expect(await old.requests.count == 2)
        #expect(await new.requests.isEmpty)

        // Idle: the labels and the next request read Settings.
        #expect(!chat.busy && chat.pinnedBinding == nil)
        #expect(chat.shownProvider?.id == ConnectorID.codex.rawValue)
        await chat.send("Cut the intro")
        await chat.waitUntilIdle()
        #expect(await new.requests.count == 1)
        #expect(chat.turns.map(\.state) == [.kept, .kept, .kept])
    }

    @Test func aSettingsChangeBeforeAllowRefusesTheOldAgentsAllow() async throws {
        let keyed = ScriptedConnector(id: .anthropic, replies: [reply([])])
        let seat = ScriptedConnector(id: .codex, replies: [reply([])])
        let editor = try open(keyed)
        defer { editor.close() }
        editor.app.connectorOverride = { $0 == ConnectorID.codex.rawValue ? seat : keyed }
        let chat = editor.agentChat
        await chat.send("First attempt")
        let approval = try #require(chat.approvalBanner)

        // The default changes in Settings before Allow: the banner's Allow is refused and the queue waits for the new agent.
        editor.app.set("llm.connector", .string(ConnectorID.codex.rawValue))
        await chat.respond(approval, allow: true)
        #expect(chat.notice == AgentChatSession.agentChangedReason)
        #expect(await keyed.requests.isEmpty)
        #expect(chat.approvalBanner == nil)
        let runOn = try #require(chat.queueRunOn)
        #expect(runOn.action == "Run on Codex")
        chat.resumeQueued(binding: runOn.binding)
        await chat.waitUntilIdle()
        #expect(await keyed.requests.isEmpty)
        #expect(await seat.requests.count == 1)
    }

    /// r16: a question ends its turn (#114), so an open question holds no agent: the provider can change at once.
    @Test func anOpenQuestionLeavesTheAgentFreeToChange() async throws {
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let editor = try open(ScriptedConnector(replies: [asking]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the open clip")
        #expect(chat.openQuestions.count == 1)
        let replacement = try #require(chat.providers.first { $0.id == ConnectorID.codex.rawValue })
        #expect(chat.providerReason(replacement) == nil)
        #expect(chat.agentChangeReason == nil)
    }

    @Test func aStopWithTwoSteersAndADraftQuotesBothInOrderAndLeavesTheDraft() async throws {
        actor Gate {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
            func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
        }
        let gate = Gate()
        let done = reply([])
        let a = ScriptedConnector(script: [{ _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) }])
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the open clip") }
        try #require(await TestDeadline.until(timeout: .seconds(90)) { await !a.requests.isEmpty })
        await chat.send("Keep the music low", steer: true)
        await chat.send("And trim the pause", steer: true)
        chat.draft = "A new idea"

        // One Stop (#112): each steer is its own quote entry, in the order they were sent, and the draft being typed stays.
        chat.stop()
        await gate.open()
        await running.value
        await chat.waitUntilIdle()
        #expect(chat.draft == "A new idea")
        #expect(chat.quote.map(\.request.text) == ["Keep the music low", "And trim the pause"])
        #expect(chat.quote.allSatisfy { $0.reason == AgentChatSession.stoppedBeforeSentReason && $0.request.aim != nil })
        // The draft blocks Edit, which stays visible with its reason.
        #expect(chat.quoteEditReason == AgentChatViewModel.editBlockedReason)
        #expect(await a.requests.count == 1)
    }

    /// r16 (decisions 1 and 2): a question ends its turn, so a steer sent while it ran is quoted as soon as the question
    /// arrives. Stop during the answer's check then holds the answer behind Run on with its question: its card says so, and
    /// Run on sends it carrying "You asked:".
    @Test(.timeLimit(.minutes(5))) func aStopDuringAnAnswersCheckHoldsTheAnswerWithItsQuestionAfterTheQuotedSteer() async throws {
        let replied = ParallelGate()
        let check = ParallelGate()
        let checks = Mutex(0)
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let done = reply([])
        let a = ScriptedConnector(script: [{ _, model in await replied.wait(); return RawCompletion(object: asking, model: model, stop: .complete) },
                                           { _, model in RawCompletion(object: done, model: model, stop: .complete) }],
                                  availability: {
            if checks.withLock({ $0 += 1; return $0 }) == 2 { await check.wait() }
            return .ready
        })
        let editor = try open(a)
        defer { editor.close(); replied.open(); check.open() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the open clip") }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await !a.requests.isEmpty })
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        await chat.send("Keep the music low", steer: true, context: [captions])
        replied.open()
        await running.value
        #expect(chat.quote.map(\.request.text) == ["Keep the music low"])
        #expect(chat.quote.first?.reason == AgentChatSession.askedFirstReason && chat.quote.first?.request.context == [captions])

        let question = try #require(chat.openQuestions.first)
        let answering = Task { await chat.answer("Crisp", to: question.turn) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { checks.withLock { $0 } >= 2 })
        chat.stop()
        check.open()
        _ = await answering.value
        await chat.waitUntilIdle()
        #expect(chat.quote.map(\.request.text) == ["Keep the music low"])
        #expect(chat.queuedBubbles.contains { $0.text == "Crisp" })
        #expect(chat.questionReason(for: question) == AgentChatViewModel.answerHeldReason)
        #expect(chat.answerableQuestions.isEmpty && chat.draft.isEmpty)
        #expect(await a.requests.count == 1)

        let runOn = try #require(chat.queueRunOn)
        chat.resumeQueued(binding: runOn.binding)
        await chat.waitUntilIdle()
        #expect(await a.requests.count == 2)
        #expect(await a.requests.last?.instruction.contains("You asked: \u{201C}Pick a tone\u{201D} My answer: Crisp") == true)
        #expect(chat.openQuestions.isEmpty)
    }

    /// r16 (decision 1): an answer sent while the thread needs approval waits as an ordinary queued row with its question;
    /// its card says a message for the clip is waiting, and after Allow it goes out carrying "You asked:".
    @Test(.timeLimit(.minutes(5))) func anAnswerSentWhileApprovalIsNeededWaitsWithItsQuestion() async throws {
        let gate = ParallelGate()
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, script: [
            { _, model in RawCompletion(object: asking, model: model, stop: .complete) },
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let editor = try open(a)
        defer { editor.close(); gate.open() }
        let chat = editor.agentChat
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten Clip 1", aim: .clip("fq-clip-1"))
        let question = try #require(chat.openQuestions.first)
        let running = Task { await chat.send("Trim Clip 3", aim: .clip("fq-clip-3")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await a.requests.count == 2 })
        // The CLI now bills to a key: another clip's request asks for approval while Clip 3 still runs.
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await chat.send("Trim Clip 2", aim: .clip("fq-clip-2"))
        try #require(await TestDeadline.until { chat.approvalBanner != nil })

        // The creator points at a moment on Clip 1 and sends from the composer: the only open question on Clip 1 takes it.
        chat.aim = .moment("fq-clip-1", seconds: 1)
        chat.draft = "Crisp"
        await chat.submitDraft()
        #expect(chat.quote.isEmpty && chat.draft.isEmpty)
        #expect(chat.queuedBubbles.contains { $0.text == "Crisp" })
        #expect(chat.questionReason(for: question) == "A message for this clip is waiting to go out.")

        gate.open()
        _ = await running.value
        await a.setAuthMethod(CLISignIn.plan.rawValue)
        let approval = try #require(chat.approvalBanner)
        await chat.respond(approval, allow: true)
        await chat.waitUntilIdle()
        let instructions = await a.requests.map(\.instruction)
        #expect(instructions.contains { $0.contains("You asked: \u{201C}Pick a tone\u{201D} My answer: Crisp") })
        #expect(chat.openQuestions.isEmpty)
    }

    /// r16 (decisions 1 and 2): an answer is an ordinary request, so each suggested answer whose check fails is its own
    /// quote entry, announced once; the question stays open, and a later answer still carries it.
    @Test(.timeLimit(.minutes(5))) func suggestedAnswersWhoseCheckFailsAreEachQuotedAndTheQuestionStaysOpen() async throws {
        let checks = Mutex(0)
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let done = reply([])
        let a = ScriptedConnector(script: [
            { _, model in RawCompletion(object: asking, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ], availability: {
            // The two suggested answers' checks find the agent down; the third answer's passes.
            (2...3).contains(checks.withLock { $0 += 1; return $0 }) ? .unavailable(reason: "Claude Code isn't running.") : .ready
        })
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the open clip")
        let question = try #require(chat.openQuestions.first)

        for answer in ["Crisp", "Warm"] {
            // The chat takes each answer; its check then fails, so the answer is quoted (the call says it wasn't sent).
            _ = await chat.answer(answer, to: question.turn)
            await chat.waitUntilIdle()
            // The failed check disabled Send (#112); a probe that finds the agent ready brings the card back.
            await chat.refreshProvider(try #require(chat.provider), using: ScriptedConnector(replies: []))
        }
        #expect(chat.quote.map(\.request.text) == ["Crisp", "Warm"])
        #expect(chat.quote.allSatisfy { $0.reason == AgentChatSession.checkFailedReason })
        #if DEBUG
        for entry in chat.quote {
            #expect(editor.announcements.filter { $0 == AgentChatViewModel.quoteAnnouncement(entry) }.count == 1)
        }
        #endif
        #expect(chat.draft.isEmpty && chat.openQuestions.map(\.turn) == [question.turn])

        // Answering from the card doesn't touch the entries, and the answer carries the question.
        let quoted = chat.quote
        #expect(await chat.answer("Crisp", to: question.turn))
        await chat.waitUntilIdle()
        #expect(chat.openQuestions.isEmpty)
        #expect(chat.quote == quoted)
        #expect(await a.requests.last?.instruction.contains("You asked: \u{201C}Pick a tone\u{201D} My answer: Crisp") == true)
        let warm = try #require(quoted.last)
        #expect(chat.editQuoted(key: warm.key))
        #expect(chat.draft == "Warm")
        #expect(await a.requests.count == 2)
    }

    /// Review 3c: an answer button sends the model's option. Quoted when its check fails and moved back with Edit, it is still
    /// the model's when the creator sends it from the composer, also with words added, until the composer has been emptied
    /// once; so its address never fills in Open Context Demo.
    @Test(.timeLimit(.minutes(5))) func anAnswerMovedBackWithEditStaysTheModelsUntilTheComposerIsEmptied() async throws {
        let checks = Mutex(0)
        let address = "https://example.org/chart"
        let asking: JSONValue = .object([
            "say": .string("Which page?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Which page should go over this?"), "answers": .array([.string("Use \(address)"), .string("Skip")])]),
        ])
        let pointing = reply([.object(["tool": .string("point_to"), "args": .object(["panel": .string("contextDemo"), "url": .string(address)])])],
                             done: false)
        let done = reply([])
        let a = ScriptedConnector(script: [
            { _, model in RawCompletion(object: asking, model: model, stop: .complete) },
            { _, model in RawCompletion(object: pointing, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: pointing, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ], availability: {
            // The answer button's check finds the agent down; every other passes.
            checks.withLock { $0 += 1; return $0 } == 2 ? .unavailable(reason: "Claude Code isn't running.") : .ready
        })
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Put a chart page over this sentence.")
        let question = try #require(chat.openQuestions.first)
        _ = await chat.answer("Use \(address)", to: question.turn)
        await chat.waitUntilIdle()
        await chat.refreshProvider(try #require(chat.provider), using: ScriptedConnector(replies: []))
        let entry = try #require(chat.quote.first)
        #expect(entry.request.text == "Use \(address)" && !entry.request.writtenByCreator)
        #expect(chat.editQuoted(key: entry.key))
        #expect(chat.draft == "Use \(address)" && chat.draftIsNotCreators)
        // Words the creator adds don't make the model's words theirs.
        chat.draft += " please"
        await chat.submitDraft()
        await chat.waitUntilIdle()
        var requests = await a.requests
        try #require(requests.count == 3)
        #expect(requests[2].instruction.contains("addressLeftOut"))
        #expect(editor.project.agentThread?.turns.last?.links?.first.map { $0.panel == "contextDemo" && $0.url == nil } == true)
        // Emptied once, what the creator writes next is theirs.
        #expect(chat.draft.isEmpty && !chat.draftIsNotCreators)
        chat.draft = "Use \(address)"
        await chat.submitDraft()
        await chat.waitUntilIdle()
        requests = await a.requests
        try #require(requests.count == 5)
        #expect(!requests[4].instruction.contains("addressLeftOut"))
        #expect(editor.project.agentThread?.turns.last?.links?.first?.url == address)
    }

    /// A chat 199 rows deep, so a second request saved at once leaves no room: the refusals below are real.
    private func nearlyFullChat(_ connector: ScriptedConnector) throws -> EditorModel {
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
        return editor
    }

    enum QuoteExit: String, CaseIterable, Sendable {
        case stop, refusedAtOnce, refusedAtOnceOverADraft, unavailable, faultAfterStop, editThenSend, editRefusedAgain, dismiss, keepUnrelated
    }

    /// The quote's invariant (#112), walked through every exit: a request the chat refused at once goes back into a composer
    /// that takes it, otherwise every unsent request has exactly one entry, in acceptance order, never beside a saved row,
    /// announced once naming its reason, and it leaves only through its own Edit or Dismiss.
    @Test(.timeLimit(.minutes(5)), arguments: QuoteExit.allCases)
    func theQuoteKeepsOneEntryPerUnsentRequestThroughEveryExit(_ exit: QuoteExit) async throws {
        actor Checks { var count = 0; func next() -> Int { count += 1; return count } }
        let gate = ParallelGate()
        let other = ParallelGate()
        let checking = ParallelGate()
        let checks = Checks()
        let done = reply([])
        let connector = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in await other.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ], availability: {
            let n = await checks.next()
            if exit == .faultAfterStop { await checking.wait() }
            return exit == .unavailable && n == 2 ? .unavailable(reason: "Down for a moment.") : .ready
        })
        // A follower must have room to wait for its own check to find the agent down.
        let editor = try exit == .unavailable ? open(connector) : nearlyFullChat(connector)
        defer { editor.close(); gate.open(); other.open(); checking.open() }
        let chat = editor.agentChat
        let clip1 = AgentAim.clip("fq-clip-1")
        if exit != .unavailable { chat.aim = clip1 }
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        let stopped = AgentChatSession.stoppedBeforeSentReason

        switch exit {
        case .refusedAtOnce, .refusedAtOnceOverADraft:
            // The chat can't save a request that would wait behind the running one: refused at once, before it was accepted.
            let running = Task { await chat.send("Tighten Clip 1") }
            try #require(await TestDeadline.until(timeout: .seconds(30)) { await !connector.requests.isEmpty })
            if exit == .refusedAtOnce {
                chat.attach(captions)
                chat.draft = "Then trim Clip 1"
                await chat.submitDraft()
                // The empty composer takes it back whole; the reason is on the line.
                #expect(chat.draft == "Then trim Clip 1" && chat.attachments == [captions] && chat.quote.isEmpty)
            } else {
                // The composer holds another draft: the request is quoted instead, never mixed in.
                chat.draft = "Another idea"
                #expect(await chat.send("Then trim Clip 1", context: [captions]) == false)
                #expect(chat.draft == "Another idea" && chat.attachments.isEmpty)
                #expect(chat.quote.map(\.request.text) == ["Then trim Clip 1"] && chat.quote.first?.request.context == [captions])
            }
            #expect(chat.notice == AgentChatSession.chatFullReason)
            gate.open()
            await running.value
            return
        case .unavailable:
            // A follower's own check finds the agent down after the chat accepted it: quoted once, composer untouched.
            let running = Task { await chat.send("Tighten Clip 1") }
            try #require(await TestDeadline.until(timeout: .seconds(30)) { await !connector.requests.isEmpty })
            #expect(await chat.send("Then trim Clip 1") == true)
            gate.open()
            await running.value
            await chat.waitUntilIdle()
            #expect(chat.quote.map(\.request.text) == ["Then trim Clip 1"])
            #expect(chat.quote.first?.reason == AgentChatSession.checkFailedReason && chat.draft.isEmpty)
        case .faultAfterStop:
            // Stop lands during a fresh request's check: it is held behind Run on, so nothing is quoted or lost.
            let sending = Task { await chat.send("Tighten Clip 1") }
            try #require(await TestDeadline.until(timeout: .seconds(30)) { await checks.count >= 1 })
            chat.stop()
            checking.open()
            await sending.value
            await chat.waitUntilIdle()
            #expect(chat.quote.isEmpty)
            #expect(chat.queuedBubbles.map(\.text) == ["Tighten Clip 1"])
            #expect(await connector.requests.isEmpty)
            return
        case .stop, .editThenSend, .editRefusedAgain, .dismiss, .keepUnrelated:
            let running = Task { await chat.send("Tighten Clip 1") }
            try #require(await TestDeadline.until(timeout: .seconds(30)) { await !connector.requests.isEmpty })
            await chat.send("Keep the music low", steer: true, context: [captions])
            await chat.send("And trim the pause", steer: true)
            chat.aim = nil
            chat.stop()
            gate.open()
            await running.value
            await chat.waitUntilIdle()
            // Both steers are quoted in the order they were sent, each with its own aim; nothing comes back into the
            // composer by itself.
            #expect(chat.quote.map(\.request.text) == ["Keep the music low", "And trim the pause"])
            #expect(chat.quote.allSatisfy { $0.reason == stopped && $0.request.aim == clip1 })
            #expect(chat.quote.first?.request.context == [captions] && chat.draft.isEmpty)
        }

        let first = try #require(chat.quote.first)
        switch exit {
        case .refusedAtOnce, .refusedAtOnceOverADraft, .unavailable, .faultAfterStop, .stop:
            break
        case .editThenSend:
            let focusBefore = chat.focusRevision
            #expect(chat.editQuoted(key: first.key))
            #expect(chat.draft == "Keep the music low" && chat.aim == clip1 && chat.attachments == [captions])
            // The move is said and focus follows it into the composer (TW3).
            #expect(chat.focusRevision > focusBefore)
            #if DEBUG
            #expect(editor.announcements.last == AgentChatViewModel.editedAnnouncement("Keep the music low"))
            #endif
            // The composer holds a draft now: the other entry's Edit is disabled, with its reason.
            #expect(chat.quote.count == 1 && chat.quoteEditReason == AgentChatViewModel.editBlockedReason)
            other.open()
            await chat.submitDraft()
            await chat.waitUntilIdle()
            // Sent: the other entry stays with its Edit enabled again, and nothing refills the composer.
            #expect(chat.draft.isEmpty && chat.quote.map(\.request.text) == ["And trim the pause"] && chat.quoteEditReason == nil)
            #expect(await connector.requests.count == 2)
        case .editRefusedAgain:
            // Another request runs, so the resend would wait in a chat with no room: refused at once into the composer
            // that gave it, back whole, the reason on the line, each time.
            let started = Task { await chat.send("Start on Clip 1", aim: clip1) }
            try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 2 })
            #expect(chat.editQuoted(key: first.key))
            for _ in 0..<2 {
                await chat.submitDraft()
                #expect(chat.draft == "Keep the music low" && chat.attachments == [captions])
                #expect(chat.notice == AgentChatSession.chatFullReason)
            }
            #if DEBUG
            #expect(editor.announcements.filter { $0 == AgentChatSession.chatFullReason }.count == 2)
            #endif
            #expect(chat.quote.map(\.request.text) == ["And trim the pause"])
            other.open()
            _ = await started.value
        case .dismiss:
            #expect(chat.dismissQuoted(key: first.key))
            #expect(chat.quote.map(\.request.text) == ["And trim the pause"] && chat.draft.isEmpty)
            // The dismissal is said, and focus goes to the next entry's Edit; after the last one, to the composer (TW3).
            #expect(chat.quoteFocusKey == chat.quote.first?.key)
            #if DEBUG
            #expect(editor.announcements.last == AgentChatViewModel.dismissedAnnouncement("Keep the music low"))
            #endif
            let focusBefore = chat.focusRevision
            #expect(chat.dismissQuoted(key: try #require(chat.quote.first).key))
            #expect(chat.quoteFocusKey == nil && chat.focusRevision > focusBefore)
        case .keepUnrelated:
            // Keep or Discard elsewhere sets only the transient line: the quote stays.
            chat.keepAll()
            #expect(chat.quote.map(\.request.text) == ["Keep the music low", "And trim the pause"])
        }
        await chat.waitUntilIdle()
        #if DEBUG
        // Each entry was announced once, naming its reason.
        for entry in chat.quote {
            #expect(editor.announcements.filter { $0.contains(AgentChatViewModel.quoteAnnouncement(entry)) }.count == 1)
        }
        #endif
        // No entry has a saved row beside it.
        let quoted = Set(chat.quote.map(\.request.text))
        #expect(!(editor.project.agentThread?.turns ?? []).contains { $0.state == .queued && quoted.contains($0.request.text) })
    }

    @Test(.timeLimit(.minutes(5))) func anAnswerSentFromTheComposerWhoseCheckFailsIsQuotedWithItsAttachment() async throws {
        actor Checks { var count = 0; func next() -> Int { count += 1; return count } }
        let checks = Checks()
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let a = ScriptedConnector(script: [{ _, model in RawCompletion(object: asking, model: model, stop: .complete) }], availability: {
            // The send's check passes; every answer's check finds the agent down.
            await checks.next() > 1 ? .unavailable(reason: "Down for a moment.") : .ready
        })
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the open clip")
        let question = try #require(chat.openQuestions.first)
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        chat.attach(captions)
        chat.draft = "Crisp, and keep it short"
        await chat.submitDraft()
        await chat.waitUntilIdle()

        // The send became the open question's answer and its check failed after the chat took it (#112): it is quoted,
        // attachment and all, the composer stays empty, and the question stays open (r16: an answer is an ordinary request).
        let entry = try #require(chat.quote.first)
        #expect(chat.quote.count == 1)
        #expect(chat.openQuestions.map(\.turn) == [question.turn])
        #expect(entry.request.text == "Crisp, and keep it short" && entry.request.context == [captions])
        #expect(chat.draft.isEmpty)

        // Edit brings the answer back as it was. Once a probe finds the agent ready (#112: the failed check disabled Send),
        // it is sent again while the agent is still down at its own check, and quoted again, never twice.
        #expect(chat.editQuoted(key: entry.key))
        #expect(chat.draft == "Crisp, and keep it short" && chat.attachments == [captions])
        await chat.refreshProvider(try #require(chat.provider), using: ScriptedConnector(replies: []))
        await chat.submitDraft()
        await chat.waitUntilIdle()
        #expect(chat.quote.map(\.request.text) == ["Crisp, and keep it short"] && chat.draft.isEmpty)
        #expect(await a.requests.count == 1)
    }

    @Test(.timeLimit(.minutes(5))) func editIgnoresTheAimChipAndBringsBackEachSteersOwnClipAndAttachment() async throws {
        let gate = ParallelGate()
        let done = reply([])
        let a = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let editor = try open(a)
        defer { editor.close(); gate.open() }
        let chat = editor.agentChat
        let clip1 = AgentAim.clip("fq-clip-1")
        let clip2 = AgentAim.clip("fq-clip-2")
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        let first = Task { await chat.send("Tighten Clip 1", aim: clip1) }
        let second = Task { await chat.send("Tighten Clip 2", aim: clip2) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await a.requests.count == 2 })
        await chat.send("Keep the music low", steer: true, aim: clip1)
        await chat.send("And trim the pause", steer: true, context: [captions], aim: clip2)
        chat.stop()
        gate.open()
        _ = await first.value
        _ = await second.value
        await chat.waitUntilIdle()
        #expect(chat.quote.map(\.request.text) == ["Keep the music low", "And trim the pause"])

        // Edit and send the Clip 1 steer (#112).
        let steer1 = try #require(chat.quote.first)
        #expect(chat.editQuoted(key: steer1.key))
        #expect(chat.aim == clip1)
        await chat.submitDraft()
        await chat.waitUntilIdle()

        // The composer holds only an aim chip, Clip 1's: the Clip 2 steer's Edit is enabled and brings back its own aim and
        // attachment.
        chat.aim = clip1
        let steer2 = try #require(chat.quote.first)
        #expect(chat.quote.count == 1 && chat.quoteEditReason == nil)
        #expect(chat.editQuoted(key: steer2.key))
        #expect(chat.draft == "And trim the pause" && chat.aim == clip2 && chat.attachments == [captions])
        #expect(await a.requests.count == 3)
    }

    @Test(.timeLimit(.minutes(5))) func eachUnsentRequestIsAnnouncedOnceNamingItsReasonEvenWithTheSameText() async throws {
        let first = ParallelGate()
        let second = ParallelGate()
        let done = reply([])
        let a = ScriptedConnector(script: [
            { _, model in await first.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in await second.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let editor = try open(a)
        defer { editor.close(); first.open(); second.open() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the open clip") }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await a.requests.count == 1 })
        await chat.send("Keep the music low", steer: true)
        chat.stop()
        first.open()
        await running.value
        await chat.waitUntilIdle()
        let told = AgentChatViewModel.quoteAnnouncement(try #require(chat.quote.first))
        #expect(told.contains(AgentChatSession.stoppedBeforeSentReason))
        #if DEBUG
        #expect(editor.announcements.filter { $0 == told }.count == 1)
        #endif

        // Edited and sent, it runs; the same text steered and stopped again is a new request (#112): it is told again, naming
        // its reason, with no comparison of texts.
        #expect(chat.editQuoted(key: try #require(chat.quote.first).key))
        let resent = Task { await chat.submitDraft() }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await a.requests.count == 2 })
        #expect(chat.quote.isEmpty)
        await chat.send("Keep the music low", steer: true)
        chat.stop()
        second.open()
        await resent.value
        await chat.waitUntilIdle()
        #expect(chat.quote.map(\.request.text) == ["Keep the music low"] && chat.draft.isEmpty)
        #if DEBUG
        #expect(editor.announcements.filter { $0 == told }.count == 2)
        #endif
    }

    @Test func aCLISwitchedToAKeyShowsKeyBillingFromTheNextCheck() async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done, done])
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        // Before any probe, the CLI's billing is unknown, never assumed to be its plan (#112).
        #expect(chat.agentLabel.hasSuffix("billing unknown"))
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        #expect(chat.agentLabel.hasSuffix("on your plan"))

        // The CLI is now signed in with an API key, which the app's own probe hasn't seen: the next check finds it (#112).
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await chat.send("Trim the pause")
        guard case .approvalRequired = chat.status else { Issue.record("Expected key approval, got \(chat.status)"); return }
        #expect(chat.approvalBanner != nil)
        #expect(chat.agentLabel.hasSuffix("billed to your key"))
        #expect(await a.requests.count == 1)
    }

    @Test func aReadyCLIWhoseSignInCantBeToldShowsBillingUnknownUntilTheProbeChanges() async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done, done])
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        #expect(chat.agentLabel.hasSuffix("on your plan"))

        // Still ready, but its sign-in no longer says how it bills: the check never leaves the plan label up (#112).
        await a.setAuthMethod(nil)
        await chat.send("Trim the pause")
        await chat.waitUntilIdle()
        #expect(chat.agentLabel.hasSuffix("billing unknown"))
        #expect(await a.requests.count == 1)

        // Idle, the newer of the app's probe and the chat's check wins (#112): a key probe, then a plan probe, shows the plan,
        // never the older check's "billing unknown".
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.apiKey.rawValue
        #expect(chat.agentLabel.hasSuffix("billed to your key"))
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        #expect(chat.agentLabel.hasSuffix("on your plan"))
    }

    @Test func aRowsAllowAfterSettingsMovedItsBindingGrantsNothingAndTheRowOffersTheNewOne() async throws {
        let gate = ParallelGate()
        let done = reply([])
        let a = ScriptedConnector(script: [{ _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) }])
        let editor = try open(a)
        defer { editor.close(); gate.open() }
        let chat = editor.agentChat
        let at = Date(timeIntervalSince1970: 1_795_790_000)
        var finished = AgentTurn(id: "turn-openai", createdAt: at, request: .init(text: "Tighten on OpenAI"), connector: "openai",
                                 model: "gpt-x", state: .pending)
        finished.completedAt = at
        var running = finished
        running.id = "turn-openai-running"
        running.state = .running
        running.completedAt = nil
        let sending = Task { await chat.send("Tighten the open clip") }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await !a.requests.isEmpty })

        // A running turn can't be drafted yet, so its row offers no Allow (#112).
        #expect(chat.skillDraftOffer(for: running) == nil)
        let shown = try #require(chat.skillDraftOffer(for: finished))

        // Settings point OpenAI elsewhere while the chat works, before the click (#112): the click grants nothing, and the row
        // now offers the binding it would really send to.
        editor.app.set("llm.baseUrl.openai", .string("https://proxy.example/v1"))
        #expect(!chat.allowPriced(shown, row: finished.id))
        #expect(!chat.keyApproved(shown.binding))
        let now = try #require(chat.skillDraftOffer(for: finished))
        #expect(now.binding.key != shown.binding.key && !chat.keyApproved(now.binding))
        #expect(chat.allowPriced(now, row: finished.id))
        #expect(chat.keyApproved(now.binding) && chat.skillDraftOffer(for: finished) == nil)
        gate.open()
        _ = await sending.value
    }

    @Test func aPricedPrepareAfterAStalePlanProbeOffersAllowOnTheRow() async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done])
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        // The app's probe: the plan.
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        let turn = try #require(editor.project.agentThread?.turns.last)
        #expect(chat.skillDraftOffer(for: turn) == nil)

        // The CLI now bills to a key, which the probe hasn't seen; the draft's own check finds it (#112): nothing is priced or
        // sent, and the row offers Allow for that exact binding.
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await chat.prepareSkillDraft(turn)?.value
        #expect(chat.skillDraftQuote == nil)
        let offer = try #require(chat.skillDraftOffer(for: turn))
        #expect(chat.skillDraftReason(for: turn) == AgentSkillDraft.keyApprovalReason)
        #expect(chat.allowPriced(offer, row: turn.id))
        #expect(chat.skillDraftOffer(for: turn) == nil)
        #expect(await a.requests.count == 1)
    }

    /// r23 C2 (EE1, CANCELIDENTITY1): version A has Q waiting behind R1; Q then runs and version B has it finished. While R2
    /// works on the same clip, a revert to A brings Q back held, Run on releases it behind R2, and a revert to B finds Q
    /// finished: no bubble, no quote, no second send, and the document and its saved file agree.
    /// r24 D6 (GG4): with B at capacity, Q's finished row the oldest of 200, R2's live row evicts it when the chat records
    /// it into B. Q is still found as ran; the history may trim it, but no bubble, quote or second send comes back.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func revertingToAVersionWhereTheRequestRanLeavesNoPhantomInTheQueue(atCapacity: Bool) async throws {
        let r1 = ParallelGate(), r2 = ParallelGate()
        let done = reply([])
        // The request's own message, not the history a later request carries.
        @Sendable func message(_ request: LLMRequest) -> String {
            let marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n"
            guard let range = request.instruction.range(of: marker) else { return request.instruction }
            return String(request.instruction[range.upperBound...].prefix { $0 != "\n" })
        }
        let step: ScriptedConnector.Reply = { request, model in
            if message(request).contains("Tighten Clip 1") { await r1.wait() }
            if message(request).contains("Shorten Clip 1") { await r2.wait() }
            return RawCompletion(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 6))
        let editor = try open(connector)
        defer { editor.close(); r1.open(); r2.open() }
        let chat = editor.agentChat
        let q = "Then trim the ending"
        let first = Task { await chat.send("Tighten Clip 1", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 1 })
        await chat.send(q, aim: .clip("fq-clip-1"))
        try #require(chat.queuedBubbles.map(\.text) == [q])
        let versionA = editor.project
        r1.open()
        await first.value
        await chat.waitUntilIdle()
        var versionB = editor.project
        let rowID = try #require(versionA.agentThread?.turns.first { $0.state == .queued && $0.request.text == q }?.id)
        try #require(versionB.agentThread?.turns.first { $0.id == rowID }.map { $0.state != .queued } == true)
        if atCapacity, var thread = versionB.agentThread, let ran = thread.turns.first(where: { $0.id == rowID }) {
            thread.turns = [ran] + (1..<AgentThreadWire.maxTurns).map { index in
                var turn = AgentTurn(id: "n\(index)", createdAt: ran.createdAt.addingTimeInterval(Double(index)),
                                     request: .init(text: "Note \(index)"), connector: ran.connector, model: ran.model,
                                     summary: "Noted.", state: .kept)
                turn.completedAt = turn.createdAt
                return turn
            }
            versionB.agentThread = thread
        }

        let second = Task { await chat.send("Shorten Clip 1", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 3 })
        editor.document.replaceProject(versionA)
        editor.reloadFromDocument(previousProjectID: versionA.id)
        #expect(chat.queuedBubbles.map(\.text) == [q])
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        editor.document.replaceProject(versionB)
        editor.reloadFromDocument(previousProjectID: versionB.id)
        #expect(chat.queuedBubbles.isEmpty)
        #expect(chat.queueRunOn == nil)
        #expect(editor.project.agentThread?.turns.filter { $0.id == rowID }.count == (atCapacity ? 0 : 1))
        #expect(editor.project.agentThread?.turns.contains { $0.state == .queued } == false)
        r2.open()
        await second.value
        await chat.waitUntilIdle()
        #expect(await connector.requests.filter { message($0).contains("\"\(q)\"") }.count == 1)
        #expect(chat.quote.isEmpty)
        #expect(chat.notice != AgentChatSession.chatFullReason)

        // The saved file agrees: Q's one finished row unless the history trimmed it, and nothing waiting, so a reopen holds
        // nothing.
        let saved = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        #expect(saved.agentThread?.turns.filter { $0.id == rowID }.count == (atCapacity ? 0 : 1))
        #expect(saved.agentThread?.turns.contains { $0.state == .queued } == false)
        let reopened = try open(connector, savedThread: saved.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.isEmpty && reopened.agentChat.queueRunOn == nil)
    }

    /// M3 (#112): a saved row refused into the quote, then Revert to the version that still has it. The file wins: one held
    /// row, no quote entry for it, and Run on sends it once.
    @Test(.timeLimit(.minutes(5))) func revertingToAVersionWithAQuotedRowKeepsOneHeldCopy() async throws {
        actor Agent {
            var checks = 0
            var down = false
            func check() -> (Int, Bool) { checks += 1; return (checks, down) }
            func set(down: Bool) { self.down = down }
        }
        let agent = Agent()
        let checking = ParallelGate()
        let done = reply([])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ], availability: {
            let (n, down) = await agent.check()
            if n == 1 { await checking.wait() }
            return down ? .unavailable(reason: "Down for a moment.") : .ready
        })
        let editor = try open(connector)
        defer { editor.close(); checking.open() }
        let chat = editor.agentChat
        // Stop lands during the request's check: it is saved behind Run on.
        let sending = Task { await chat.send("Tighten Clip 1", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await agent.checks >= 1 })
        chat.stop()
        checking.open()
        await sending.value
        await chat.waitUntilIdle()
        try #require(chat.queuedBubbles.map(\.text) == ["Tighten Clip 1"])
        let saved = editor.project

        // The agent goes down before Run on: the check fails, so the row is gone and the request is quoted.
        await agent.set(down: true)
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        try #require(chat.quote.map(\.request.text) == ["Tighten Clip 1"] && chat.queuedBubbles.isEmpty)

        // Revert to the version that still has the row: it comes back held, and its quote entry goes.
        editor.document.replaceProject(saved)
        editor.reloadFromDocument(previousProjectID: saved.id)
        #expect(chat.queuedBubbles.map(\.text) == ["Tighten Clip 1"])
        #expect(chat.quote.isEmpty)

        // The agent is back, and the picker's probe says so.
        await agent.set(down: false)
        await chat.refreshProvider(try #require(chat.provider), using: ScriptedConnector(replies: []))
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 1)
        #expect(chat.quote.isEmpty && chat.queuedBubbles.isEmpty)
    }

    #if DEBUG
    /// r23 C6 (EE2): two refusals of the same saved request with a Revert between them are each spoken once. The Revert
    /// takes the first quote back and forgets that it was said, so the second refusal, under the same acceptance number, is
    /// said again; an ordinary refresh afterwards says nothing.
    @Test(.timeLimit(.minutes(5))) func eachRefusalAroundARevertIsSpokenOnce() async throws {
        actor Agent {
            var checks = 0
            var down = false
            func check() -> (Int, Bool) { checks += 1; return (checks, down) }
            func set(down: Bool) { self.down = down }
        }
        let agent = Agent()
        let checking = ParallelGate()
        let connector = ScriptedConnector(script: [], availability: {
            let (n, down) = await agent.check()
            if n == 1 { await checking.wait() }
            return down ? .unavailable(reason: "Down for a moment.") : .ready
        })
        let editor = try open(connector)
        defer { editor.close(); checking.open() }
        let chat = editor.agentChat
        let sending = Task { await chat.send("Tighten Clip 1", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await agent.checks >= 1 })
        chat.stop()
        checking.open()
        await sending.value
        await chat.waitUntilIdle()
        try #require(chat.queuedBubbles.map(\.text) == ["Tighten Clip 1"])
        let saved = editor.project
        func spoken() -> Int { editor.announcements.filter { $0.hasPrefix("Not sent: “Tighten Clip 1”") }.count }

        await agent.set(down: true)
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        try #require(chat.quote.map(\.request.text) == ["Tighten Clip 1"])
        #expect(spoken() == 1)

        editor.document.replaceProject(saved)
        editor.reloadFromDocument(previousProjectID: saved.id)
        try #require(chat.quote.isEmpty && chat.queuedBubbles.map(\.text) == ["Tighten Clip 1"])

        // The probe says the agent is ready again, then it goes down before the click.
        await agent.set(down: false)
        await chat.refreshProvider(try #require(chat.provider), using: ScriptedConnector(replies: []))
        await agent.set(down: true)
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        try #require(chat.quote.map(\.request.text) == ["Tighten Clip 1"])
        #expect(spoken() == 2)

        editor.refresh()
        await chat.refreshProvider(try #require(chat.provider), using: ScriptedConnector(replies: []))
        #expect(spoken() == 2)
        #expect(await connector.requests.isEmpty)
    }
    #endif

    private func savedQueue(_ texts: [String]) -> AgentThread {
        .init(id: "held", turns: texts.enumerated().map { index, text in
            AgentTurn(id: "t\(index + 1)", createdAt: Date(timeIntervalSince1970: 1_795_790_000 + Double(index)),
                      request: .init(text: text, aim: .clip("fq-clip-1")), connector: "claude-code", model: "fixture", state: .queued)
        })
    }

    /// r23 C7 (EE3): with the recording missing, a queued row's × still reaches the file. The removal changes only the chat's
    /// waiting rows, which need no recording, so the document and a reopen hold just the other request. While the chat can't
    /// change the project at all, the × stays, disabled, and says why.
    @Test func removingAQueuedRequestWithTheRecordingMissingReachesTheFile() async throws {
        let editor = try open(ScriptedConnector(replies: []), savedThread: savedQueue(["Saved A", "Saved B"]))
        defer { editor.close() }
        editor.mediaResolved = false
        try #require(!editor.capabilities.media && editor.capabilities.writable)
        let chat = editor.agentChat
        try #require(chat.queuedBubbles.map(\.text) == ["Saved A", "Saved B"])

        editor.projectSwitchLocked = true
        #expect(chat.removeQueuedReason == "Wait for the project switch to finish.")
        #expect(!chat.removeQueued(id: try #require(chat.queuedBubbles.first).id))
        #expect(chat.queuedBubbles.map(\.text) == ["Saved A", "Saved B"])
        editor.projectSwitchLocked = false

        #expect(chat.removeQueuedReason == nil)
        #expect(chat.removeQueued(id: try #require(chat.queuedBubbles.first).id))
        #expect(chat.queuedBubbles.map(\.text) == ["Saved B"])
        #expect(editor.project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved B"])
        let saved = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let reopened = try open(ScriptedConnector(replies: []), savedThread: saved.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.map(\.text) == ["Saved B"])
    }

    /// r23 C7 (EE3 with B1): S is held, removed, and B starts its check from idle on S's clip. A Revert brings S back held
    /// while the recording is still being looked up; B passes its check and yields to S. B's waiting row reaches the
    /// document, so a save and reopen hold S then B.
    @Test(.timeLimit(.minutes(5))) func aYieldDuringARevertWhileTheRecordingIsLookedUpReachesTheFile() async throws {
        let checks = Mutex(0)
        let checking = ParallelGate()
        let connector = ScriptedConnector(script: [], availability: {
            if checks.withLock({ $0 += 1; return $0 }) == 1 { await checking.wait() }
            return .ready
        })
        let editor = try open(connector, savedThread: savedQueue(["Saved S"]))
        defer { editor.close(); checking.open() }
        let chat = editor.agentChat
        let original = editor.project
        #expect(chat.removeQueued(id: try #require(chat.queuedBubbles.first).id))
        let sending = Task { await chat.send("Tighten B", aim: .clip("fq-clip-1")) }
        defer { sending.cancel() }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { checks.withLock { $0 } >= 1 })

        editor.document.replaceProject(original)
        editor.reloadFromDocument(previousProjectID: original.id)
        editor.mediaResolved = false
        try #require(!editor.capabilities.media)
        checking.open()
        try #require(await TestDeadline.until(timeout: .seconds(30)) { chat.queuedBubbles.map(\.text) == ["Saved S", "Tighten B"] })
        #expect(editor.project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved S", "Tighten B"])
        let saved = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let reopened = try open(ScriptedConnector(replies: []), savedThread: saved.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.map(\.text) == ["Saved S", "Tighten B"])
        #expect(await connector.requests.isEmpty)
    }

    #if DEBUG
    /// r25 E1 (MERGE1, replaces r24 D1's refused run save): a Revert to a version whose recording is missing lands while a
    /// run is in flight and a request waits behind it. The chat pauses at once: the run stops as Stop stops it, its stopped
    /// row reaches the document, and the waiting request stays behind Run on with its row. After the next sync, a save and a
    /// reopen, nothing is lost and nothing went out again.
    @Test(.timeLimit(.minutes(5))) func aRevertToAMissingRecordingStopsTheRunAndKeepsItsStoppedRow() async throws {
        let gate = ParallelGate()
        let started = Mutex(0)
        let connector = ScriptedConnector(script: [{ _, model in
            started.withLock { $0 += 1 }
            await gate.wait()
            return RawCompletion(object: Self.doneReply, model: model, stop: .complete)
        }])
        let editor = try open(connector)
        defer { editor.close(); gate.open() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten clip one", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { started.withLock { $0 } == 1 })
        let queueing = Task { await chat.send("Then trim the ending", aim: .clip("fq-clip-1")) }
        defer { queueing.cancel() }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { chat.queuedBubbles.map(\.text) == ["Then trim the ending"] })
        let saved = editor.project

        editor.document.replaceProject(saved)
        editor.reloadFromDocument(previousProjectID: saved.id)
        Self.loseRecording(editor)
        #expect(chat.notice == AgentChatViewModel.stoppedRecordingMissing)
        gate.open()
        await running.value
        await chat.waitUntilIdle()
        let first = { (project: Project) in project.agentThread?.turns.first { $0.request.text == "Tighten clip one" }?.state }
        let queued = { (project: Project) in project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) }
        #expect(first(editor.project) == .stopped, "the stopped row reaches the document without the recording")
        #expect(queued(editor.project) == ["Then trim the ending"])
        #expect(chat.queuedBubbles.map(\.text) == ["Then trim the ending"] && chat.queueRunOn != nil)

        chat.syncProject()
        let file = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        #expect(first(file) == .stopped && queued(file) == ["Then trim the ending"])
        let reopened = try open(ScriptedConnector(replies: []), savedThread: file.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.map(\.text) == ["Then trim the ending"])
        #expect(reopened.agentChat.needsResumeQueued)
        #expect(started.withLock { $0 } == 1, "nothing went out after the recording went missing")
    }

    /// r24 D1 (GG5): Rewrite measures a take and writes its speaking-rate sample straight to the document. × on a held
    /// request afterwards, with the recording there, keeps that sample: the chat syncs from the editor first and only its
    /// waiting rows change.
    @Test func removingAQueuedRequestKeepsAMeasuredTakesSample() async throws {
        let editor = try open(ScriptedConnector(replies: []), savedThread: savedQueue(["Saved A", "Saved B"]))
        defer { editor.close() }
        let chat = editor.agentChat
        try #require(chat.sessionForTesting != nil && editor.capabilities.media)
        try #require(chat.queuedBubbles.map(\.text) == ["Saved A", "Saved B"])
        let rewrite = RewriteSession(editor: editor, scope: .selection(12...25),
            envelope: AudioEnvelope(sampleRate: 48_000, levels: Array(repeating: 0.01, count: 10_000)),
            connector: RewriteConnector(connector: RewriteFixtureConnector(), model: "fixture-local", name: "Fixture", group: "local", plan: ""))
        let take = UUID()
        rewrite.recordSpeakingRate(model: "eleven_multilingual_v2", recordID: "voice-1", take: take, measured: 1.3, baseline: 1)
        let key = VoiceLabRateCalibration.projectKey("eleven_multilingual_v2")
        try #require(editor.project.voiceLab.speakingRateSamples?[key]?.map(\.id) == [take.uuidString])

        #expect(chat.removeQueued(id: try #require(chat.queuedBubbles.first).id))
        #expect(editor.project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved B"])
        let file = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        #expect(file.voiceLab.speakingRateSamples?[key]?.map(\.id) == [take.uuidString])
        #expect(file.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved B"])
    }

    /// r24 D1 (GG3): Before shows a pending proposal while a Revert looks up the recording. × on a held request changes
    /// only the waiting rows, so it never cancels that lookup: the removal is saved, and once the lookup answers the
    /// recording is usable.
    @Test(.timeLimit(.minutes(5))) func removingAQueuedRowInBeforeKeepsTheRevertsRecordingLookup() async throws {
        var thread = savedQueue(["Saved A", "Saved B"])
        var pending = AgentTurn(id: "p1", createdAt: Date(timeIntervalSince1970: 1_795_789_000), request: .init(text: "Tighten clip one"),
                                connector: "claude-code", model: "fixture", summary: "Tightened.", state: .pending)
        pending.completedAt = pending.createdAt
        thread.turns.insert(pending, at: 0)
        let editor = try open(ScriptedConnector(replies: []), savedThread: thread, demo: false)
        defer { editor.close() }
        let chat = editor.agentChat
        editor.agentPreviewChoice = .before
        try #require(editor.agentPreviewMode == .before)
        let lookup = ParallelGate()
        let lookups = Mutex(0)
        editor.mediaLookupForTests = { project in
            lookups.withLock { $0 += 1 }
            await lookup.wait()
            return URL(fileURLWithPath: project.media.source.absolutePath)
        }
        defer { lookup.open() }
        let original = editor.project
        editor.document.replaceProject(original)
        editor.reloadFromDocument(previousProjectID: original.id)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { lookups.withLock { $0 } == 1 })
        try #require(!editor.capabilities.media && editor.agentPreviewMode == .before)
        try #require(chat.queuedBubbles.map(\.text) == ["Saved A", "Saved B"])

        #expect(chat.removeQueued(id: try #require(chat.queuedBubbles.first).id))
        #expect(editor.project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved B"])
        lookup.open()
        let usable = await TestDeadline.until(timeout: .seconds(5)) { editor.capabilities.media }
        #expect(usable, "the Revert's lookup answered, so the recording is usable")
        #expect(lookups.withLock { $0 } == 1)
        let file = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        #expect(file.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved B"])
    }
    #endif

    #if DEBUG
    /// The recording's check answered without finding it, as a Revert to a version whose recording is gone or an ejected
    /// drive leaves it (r25 E1).
    static func loseRecording(_ editor: EditorModel) {
        editor.markMediaCheckedForAudit()
        editor.mediaResolved = false
    }

    nonisolated private static func message(_ request: LLMRequest) -> String {
        let marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n"
        guard let range = request.instruction.range(of: marker) else { return request.instruction }
        return String(request.instruction[range.upperBound...].prefix { $0 != "\n" })
    }

    /// r25 E1 (ACCEPTANCE1, replaces r24 D8's admission rollback): R runs and Q waits behind it when the recording goes
    /// missing. The chat pauses at once: R stops, with "Stopped: the recording is missing.", Q never goes out and waits
    /// behind Run on, which stays in sight with the reason. Locate clears the line, and Run on sends Q once.
    @Test(.timeLimit(.minutes(5))) func aMissingRecordingPausesTheChatUntilLocate() async throws {
        let gate = ParallelGate()
        let done = Self.doneReply
        let step: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten Clip 1") { await gate.wait() }
            return RawCompletion(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))
        let editor = try open(connector)
        defer { editor.close(); gate.open() }
        let chat = editor.agentChat
        let q = "Then trim the ending"
        let first = Task { await chat.send("Tighten Clip 1", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 1 })
        await chat.send(q, aim: .clip("fq-clip-1"))
        try #require(chat.queuedBubbles.map(\.text) == [q])

        Self.loseRecording(editor)
        #expect(chat.notice == AgentChatViewModel.stoppedRecordingMissing)
        gate.open()
        await first.value
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 1, "Q never went out while the recording was missing")
        #expect(chat.queuedBubbles.map(\.text) == [q])
        let runOn = try #require(chat.queueRunOn)
        #expect(chat.disabledReason == EditorModel.chatRecordingMissingReason)
        chat.resumeQueued(binding: runOn.binding)
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 1, "Run on waits with its reason")
        #expect(editor.project.agentThread?.turns.first { $0.request.text == "Tighten Clip 1" }?.state == .stopped)

        editor.mediaResolved = true
        #expect(chat.notice == nil, "Locate clears the hold line")
        #expect(chat.disabledReason == nil)
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        #expect(await connector.requests.filter { Self.message($0).contains("\"\(q)\"") }.count == 1)
        #expect(chat.queuedBubbles.isEmpty && chat.queueRunOn == nil)
    }

    /// r25 E1 (REGRESSIONS4): a usable recording being checked again, as after Locate or an Undo or Redo across a relink,
    /// doesn't hold the chat. Q, waiting behind R, is promoted and goes out while the check is still running.
    @Test(.timeLimit(.minutes(5))) func aRecheckOfAUsableRecordingDoesntHoldAPromotion() async throws {
        let gate = ParallelGate()
        let done = Self.doneReply
        let step: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten Clip 1") { await gate.wait() }
            return RawCompletion(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))
        let editor = try open(connector, demo: false)
        defer { editor.close(); gate.open() }
        await editor.waitForPendingPreviewForAudit()
        editor.markRecordingMediaReady()
        let chat = editor.agentChat
        let lookup = ParallelGate()
        let lookups = Mutex(0)
        editor.mediaLookupForTests = { project in
            lookups.withLock { $0 += 1 }
            await lookup.wait()
            return URL(fileURLWithPath: project.media.source.absolutePath)
        }
        defer { lookup.open() }
        let q = "Then trim the ending"
        let first = Task { await chat.send("Tighten Clip 1", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 1 })
        await chat.send(q, aim: .clip("fq-clip-1"))
        try #require(chat.queuedBubbles.map(\.text) == [q])

        // The recording's check starts again, as an Undo or Redo across a relink starts it.
        editor.schedulePreviewUpdate(mediaChanged: true)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { lookups.withLock { $0 } == 1 })
        try #require(!editor.mediaMissing && editor.chatWriteReason == nil)
        gate.open()
        await first.value
        let sent = await TestDeadline.until(timeout: .seconds(30)) {
            await connector.requests.filter { Self.message($0).contains("\"\(q)\"") }.count == 1
        }
        #expect(sent, "the promotion went out while the check ran")
        #expect(chat.queueRunOn == nil && chat.notice == nil)
        lookup.open()
        await chat.waitUntilIdle()
        #expect(await connector.requests.filter { Self.message($0).contains("\"\(q)\"") }.count == 1)
    }

    /// r26 F5 (KK2): an Undo of Locate media puts back a source that was never found usable, and its check is slow. Until
    /// the check answers, the chat holds new work with "Checking the recording…" and stops nothing: Run on sends nothing and
    /// the request waits. A check that doesn't find it becomes the missing recording's hold; one that does lets Run on send
    /// the request once.
    @Test(.timeLimit(.minutes(5)), arguments: [true, false])
    func anUnverifiedSourceHoldsTheChatUntilItsCheckAnswers(found: Bool) async throws {
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector, savedThread: savedQueue(["Saved A"]), demo: false)
        defer { editor.close() }
        await editor.waitForPendingPreviewForAudit()
        editor.markRecordingMediaReady()
        let chat = editor.agentChat
        try #require(chat.queuedBubbles.map(\.text) == ["Saved A"] && chat.disabledReason == nil)
        let lookup = ParallelGate()
        let lookups = Mutex(0)
        editor.mediaLookupForTests = { project in
            lookups.withLock { $0 += 1 }
            await lookup.wait()
            if !found { throw CocoaError(.fileNoSuchFile) }
            return URL(fileURLWithPath: project.media.source.absolutePath)
        }
        defer { lookup.open() }

        // The Undo of Locate media: the source goes back to a path no check has found.
        var undone = editor.project
        undone.media.source.absolutePath = "/Volumes/Gone/talk.mov"
        undone.media.source.relativePath = nil
        try #require(editor.replace(undone, name: "Locate media") != nil)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { lookups.withLock { $0 } == 1 })
        #expect(chat.disabledReason == "Checking the recording…")
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        #expect(await connector.requests.isEmpty)
        #expect(chat.queuedBubbles.map(\.text) == ["Saved A"])
        #expect(chat.notice == nil, "a check stops nothing")

        lookup.open()
        let answered = await TestDeadline.until(timeout: .seconds(30)) { editor.mediaChecked }
        try #require(answered)
        if found {
            #expect(chat.disabledReason == nil)
            chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
            await chat.waitUntilIdle()
            #expect(await connector.requests.count == 1)
            #expect(chat.queuedBubbles.isEmpty)
        } else {
            #expect(chat.disabledReason == "Locate the recording to chat. Your edits are all here.")
            #expect(await connector.requests.isEmpty)
            #expect(chat.queuedBubbles.map(\.text) == ["Saved A"])
        }
    }

    /// r26b G1 (MM1, R26MAC4): with several spoken recordings, a Revert to a version whose recording differs starts the one
    /// check that answers "Checking the recording…", and a tab switch while it is out cuts it short. The switch runs the
    /// check again, so the hold always ends: a found recording lets Run on send the request once, a missing one becomes the
    /// missing recording's pause.
    @Test(.timeLimit(.minutes(5)), arguments: [true, false], [true, false])
    func aRevertsCheckStillEndsTheHold(found: Bool, switchTab: Bool) async throws {
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let recordings = try SharedResources.locate().root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")
        let spoken = try JSONProjectStore.decode(Data(contentsOf: recordings))
        let editor = try open(connector, savedThread: savedQueue(["Saved A"]), demo: false) { $0 = spoken }
        defer { editor.close() }
        try #require(editor.checksPrimaryRecording && editor.project.edits.activeClipId != nil)
        await editor.waitForPendingPreviewForAudit()
        editor.markRecordingMediaReady()
        let chat = editor.agentChat
        try #require(chat.queuedBubbles.map(\.text) == ["Saved A"] && chat.disabledReason == nil)
        let lookup = ParallelGate()
        let lookups = Mutex(0)
        editor.mediaLookupForTests = { project in
            lookups.withLock { $0 += 1 }
            await lookup.wait()
            if !found { throw CocoaError(.fileNoSuchFile) }
            return URL(fileURLWithPath: project.media.source.absolutePath)
        }
        defer { lookup.open() }

        // Revert To a version that used another copy of the recording, on a slow volume.
        var version = editor.project
        version.media.source.absolutePath = "/Volumes/Slow/DJI_0007.MOV"
        version.media.source.relativePath = nil
        editor.document.replaceProject(version)
        editor.reloadFromDocument(previousProjectID: version.id)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { lookups.withLock { $0 } == 1 })
        #expect(chat.disabledReason == "Checking the recording…")
        // Full Take while the volume reads: the tab switch reschedules the preview and cuts the check short.
        if switchTab {
            editor.activate(nil)
            try #require(editor.project.edits.activeClipId == nil)
        }

        lookup.open()
        let answered = await TestDeadline.until(timeout: .seconds(20)) { editor.mediaChecked }
        #expect(answered, "the check a tab switch cut short runs again and answers")
        if !found {
            await editor.waitForPendingPreviewForAudit()
            let primary = try #require(editor.recordingRegions.first { $0.prefix.isEmpty })
            #expect(editor.recordingLocateDisabledReason(primary) == nil)
        }
        if found {
            #expect(chat.disabledReason == nil)
            chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
            await chat.waitUntilIdle()
            #expect(await connector.requests.count == 1)
            #expect(chat.queuedBubbles.isEmpty)
        } else {
            #expect(chat.disabledReason == EditorModel.chatRecordingMissingReason)
            #expect(await connector.requests.isEmpty)
            #expect(chat.queuedBubbles.map(\.text) == ["Saved A"])
        }
    }

    /// r26b G2 (R26MAC3): a check of a new source holds new chat work only. A turn already running when the source changed
    /// keeps writing its own row: it finishes while the check is out, and the saved file holds the finished row once the
    /// check finds the recording. (A proposal planned before the change is refused as stale by the Core either way.)
    @Test(.timeLimit(.minutes(5)))
    func aRunningTurnsWritesLandWhileANewSourceIsChecked() async throws {
        let step = ParallelGate()
        let done = Self.doneReply
        let connector = ScriptedConnector(script: [{ _, model in await step.wait(); return RawCompletion(object: done, model: model, stop: .complete) }])
        let editor = try open(connector, demo: false)
        defer { editor.close(); step.open() }
        await editor.waitForPendingPreviewForAudit()
        editor.markRecordingMediaReady()
        let chat = editor.agentChat
        let lookup = ParallelGate()
        let lookups = Mutex(0)
        editor.mediaLookupForTests = { project in
            lookups.withLock { $0 += 1 }
            await lookup.wait()
            return URL(fileURLWithPath: project.media.source.absolutePath)
        }
        defer { lookup.open() }
        let run = Task { await chat.send("Make a clip") }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 1 })
        let row = try #require(editor.project.agentThread?.turns.first { $0.request.text == "Make a clip" })
        try #require(row.state == .running)

        // The source changes under the running turn (an Undo across Locate media), and its check is slow.
        var undone = editor.project
        undone.media.source.absolutePath = "/Volumes/Slow/talk.mov"
        undone.media.source.relativePath = nil
        try #require(editor.replace(undone, name: "Locate media") != nil)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { lookups.withLock { $0 } == 1 })
        try #require(chat.disabledReason == "Checking the recording…")

        step.open()
        let landed = await TestDeadline.until(timeout: .seconds(60)) {
            editor.project.agentThread?.turns.first { $0.id == row.id }?.state == .kept
        }
        #expect(landed, "the running turn's finished row lands while the check is out")
        #expect(!editor.mediaChecked && chat.disabledReason == "Checking the recording…")

        lookup.open()
        try #require(await TestDeadline.until(timeout: .seconds(30)) { editor.mediaChecked })
        await run.value
        await chat.waitUntilIdle()
        #expect(chat.disabledReason == nil)
        let saved = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let savedRow = saved.agentThread?.turns.first { $0.id == row.id }
        #expect(savedRow?.state == .kept)
        #expect(savedRow?.summary == "Opened on the result.")
    }

    /// r26b G3 (R26MAC1, R26MAC2): Locate found the moved recording usable, so the check its relink starts keeps the chat
    /// writable, for one recording and for several files (whose primary Locate checks exactly): while that check is out, the
    /// chat has no reason and a waiting request goes out with Run on.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func locateKeepsTheChatWritableWhileItsRecordingIsCheckedAgain(multiFile: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let moved = directory.appendingPathComponent("talk.mov")
        let bytes = Data("the moved recording".utf8)
        try bytes.write(to: moved)
        let key = try JSONProjectStore.contentKey(for: moved)
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        var thread = savedQueue(["Saved A", "Finished"])
        thread.turns[1].state = .kept
        thread.turns[1].completedAt = thread.turns[1].createdAt
        let editor = try open(connector, savedThread: thread, demo: false) { project in
            project.media.source.absolutePath = "/Volumes/Gone/talk.mov"
            project.media.source.relativePath = nil
            project.media.source.contentKey = key
            project.media.source.sizeBytes = Int64(bytes.count)
            if multiFile {
                var companion = project.media.source
                companion.contentKey = "companion"
                companion.absolutePath = "/Volumes/Gone/companion.mov"
                project.media.additionalSources = [companion]
            }
        }
        defer { editor.close() }
        try #require(editor.requiresExactPrimaryLocate == multiFile && !editor.checksPrimaryRecording)
        await editor.waitForPendingPreviewForAudit()
        let chat = editor.agentChat
        let lookup = ParallelGate()
        let lookups = Mutex(0)
        editor.mediaLookupForTests = { project in
            if lookups.withLock({ $0 += 1; return $0 }) == 1 { throw CocoaError(.fileNoSuchFile) }
            await lookup.wait()
            return URL(fileURLWithPath: project.media.source.absolutePath)
        }
        defer { lookup.open() }
        editor.schedulePreviewUpdate(mediaChanged: true)
        await editor.waitForPendingPreviewForAudit()
        try #require(editor.mediaMissing && chat.disabledReason == EditorModel.chatRecordingMissingReason)

        await editor.prepareMediaRelink(url: moved, probe: MediaProbeResult(durationSeconds: editor.project.media.source.durationSeconds, isPlayable: true))
        if editor.mediaRelinkCandidate != nil { await editor.confirmMediaRelink() }
        try #require(editor.project.media.source.absolutePath == moved.path)
        #expect(editor.project.agentThread?.turns.map(\.id) == ["t1", "t2"])
        try #require(await TestDeadline.until(timeout: .seconds(30)) { lookups.withLock { $0 } == 2 })
        #expect(!editor.mediaChecked, "the relink's own check is still out")
        #expect(editor.chatWriteReason == nil)
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 1, "the waiting request went out")
        #expect(chat.queuedBubbles.isEmpty)
    }

    /// r25 E1 (II8): a waiting request that holds a receipt is run with Run on, and its connector check is still out when
    /// the recording goes missing; then the check fails (the local server stopped answering). The request isn't consumed,
    /// quoted or removed: it waits behind Run on with its queued row and its receipt, in the document and after a reopen.
    /// After Locate, Run on sends it once.
    @Test(.timeLimit(.minutes(5))) func aCheckInFlightGoesBehindRunOnWhenTheRecordingGoesMissing() async throws {
        var thread = savedQueue(["Saved A"])
        thread.turns[0].events = [.init(kind: .bought, undoName: "Add music", target: "Clip 1", at: thread.turns[0].createdAt)]
        let checks = Mutex(0)
        let checking = ParallelGate()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }],
                                          availability: {
            if checks.withLock({ $0 += 1; return $0 }) == 1 {
                await checking.wait()
                return .unavailable(reason: "The local server stopped answering.")
            }
            return .ready
        })
        let editor = try open(connector, savedThread: thread)
        defer { editor.close(); checking.open() }
        let chat = editor.agentChat
        let receipts = { (project: Project) in (project.agentThread?.turns ?? []).flatMap(\.events).filter { $0.kind == .bought }.count }
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        try #require(await TestDeadline.until(timeout: .seconds(30)) { checks.withLock { $0 } == 1 })

        Self.loseRecording(editor)
        checking.open()
        await chat.waitUntilIdle()
        #expect(await connector.requests.isEmpty)
        #expect(chat.quote.isEmpty, "the request is held, not quoted back")
        #expect(chat.queuedBubbles.map(\.text) == ["Saved A"] && chat.queueRunOn != nil)
        #expect(editor.project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved A"])
        #expect(receipts(editor.project) == 1)
        let file = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let reopened = try open(ScriptedConnector(replies: []), savedThread: file.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.map(\.text) == ["Saved A"])

        editor.mediaResolved = true
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 1)
        #expect(chat.queuedBubbles.isEmpty)
        #expect(receipts(editor.project) == 1)
    }

    /// r25 E1 (ACCEPTANCE3): R runs and Q waits behind it when a project switch starts (File › Open on a slow volume).
    /// R finishes during the switch. Q doesn't start then, and nothing tells the creator to locate a recording that is
    /// there: the composer names the switch. When the switch ends without leaving, Run on sends Q once.
    @Test(.timeLimit(.minutes(5))) func aPromotionDuringAProjectSwitchWaitsWithTheSwitchsReason() async throws {
        let gate = ParallelGate()
        let done = Self.doneReply
        let step: ScriptedConnector.Reply = { request, model in
            if Self.message(request).contains("Tighten Clip 1") { await gate.wait() }
            return RawCompletion(object: done, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))
        let editor = try open(connector)
        defer { editor.close(); gate.open() }
        let chat = editor.agentChat
        let q = "Then trim the ending"
        let first = Task { await chat.send("Tighten Clip 1", aim: .clip("fq-clip-1")) }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 1 })
        await chat.send(q, aim: .clip("fq-clip-1"))
        try #require(chat.queuedBubbles.map(\.text) == [q])

        editor.projectSwitchLocked = true
        gate.open()
        await first.value
        await chat.waitUntilIdle()
        #expect(editor.project.agentThread?.turns.first { $0.request.text == "Tighten Clip 1" }?.state != .stopped,
                "a switch stops nothing at once")
        #expect(await connector.requests.filter { Self.message($0).contains("\"\(q)\"") }.isEmpty)
        #expect(chat.disabledReason == "Wait for the project switch to finish.")
        #expect(chat.notice?.contains("Locate the recording") != true)
        #expect(chat.queuedBubbles.map(\.text) == [q])

        editor.projectSwitchLocked = false
        #expect(chat.notice?.contains("Locate the recording") != true)
        chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
        await chat.waitUntilIdle()
        #expect(await connector.requests.filter { Self.message($0).contains("\"\(q)\"") }.count == 1)
    }

    /// r25 E1 (ACCEPTANCE3): while a project switch is under way the chat names the switch, even with the recording missing
    /// too, and once the switch ends it names the recording.
    @Test func aProjectSwitchShowsItsOwnReason() throws {
        let editor = try open(ScriptedConnector(replies: []), savedThread: savedQueue(["Saved A"]))
        defer { editor.close() }
        let chat = editor.agentChat
        Self.loseRecording(editor)
        editor.projectSwitchLocked = true
        #expect(chat.disabledReason == EditorModel.chatSwitchReason)
        #expect(chat.removeQueuedReason == EditorModel.chatSwitchReason)
        editor.projectSwitchLocked = false
        #expect(chat.disabledReason == EditorModel.chatRecordingMissingReason)
        #expect(chat.removeQueuedReason == nil, "× works without the recording")
        editor.mediaResolved = true
        #expect(chat.disabledReason == nil)
    }

    /// r25 E6: a chat without a session (an install missing its shared resources) removes a waiting row through the same
    /// row merge as the chat's own ×, so it works with the recording missing: the row leaves the document, the file and a
    /// reopen.
    @Test func aChatWithoutASessionRemovesAQueuedRowWithTheRecordingMissing() throws {
        let editor = try open(ScriptedConnector(replies: []), savedThread: savedQueue(["Saved A", "Saved B"]))
        defer { editor.close() }
        let chat = editor.agentChat
        chat.detachSessionForTesting()
        Self.loseRecording(editor)
        try #require(chat.sessionForTesting == nil && editor.mediaMissing)
        let id = try #require(chat.queuedBubbles.first { $0.text == "Saved A" }).id
        #expect(chat.removeQueued(id: id))
        #expect(editor.project.agentThread?.turns.filter { $0.state == .queued }.map(\.request.text) == ["Saved B"])
        let file = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        let reopened = try open(ScriptedConnector(replies: []), savedThread: file.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.map(\.text) == ["Saved B"])
    }

    /// r25 E1 (MERGE2, replaces r24 D7's receipt-row hold): an older project's waiting row can hold a receipt. Its × works
    /// with the recording missing: the receipt moves into the history, and the document, the file and a reopen count it once.
    @Test func aQueuedRowWithAReceiptLeavesWithTheRecordingMissing() async throws {
        var thread = savedQueue(["Saved A", "Saved B"])
        var kept = AgentTurn(id: "h1", createdAt: Date(timeIntervalSince1970: 1_795_789_000), request: .init(text: "Add music"),
                             connector: "claude-code", model: "fixture", summary: "Added.", state: .kept)
        kept.completedAt = kept.createdAt
        thread.turns.insert(kept, at: 0)
        thread.turns[1].events = [.init(kind: .bought, undoName: "Add music", target: "Clip 1", at: thread.turns[1].createdAt)]
        let editor = try open(ScriptedConnector(replies: []), savedThread: thread)
        defer { editor.close() }
        let chat = editor.agentChat
        let receipts = { (project: Project) in (project.agentThread?.turns ?? []).flatMap(\.events).filter { $0.kind == .bought }.count }
        let id = try #require(chat.queuedBubbles.first { $0.text == "Saved A" }).id
        Self.loseRecording(editor)
        try #require(editor.mediaMissing)
        #expect(chat.removeQueuedReason(id: id) == nil)
        #expect(chat.removeQueued(id: id))
        #expect(chat.queuedBubbles.map(\.text) == ["Saved B"])
        #expect(receipts(editor.project) == 1)
        #expect(editor.project.agentThread?.turns.first { $0.id == "h1" }?.events.count == 1)
        let file = try ProjectJSON.decode(ProjectJSON.encode(editor.project))
        #expect(receipts(file) == 1 && file.agentThread?.turns.first { $0.id == "h1" }?.events.count == 1)
        let reopened = try open(ScriptedConnector(replies: []), savedThread: file.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.map(\.text) == ["Saved B"])
        #expect(receipts(reopened.project) == 1)
    }
    #endif

    /// M1's Mac twin (#112): Run on while the composer's Stop is still unwinding a request it caught in its check. The first
    /// click reaches the chat: the caught request starts again once, the one queued behind it runs once.
    @Test(.timeLimit(.minutes(5))) func runOnWhileAStoppedCheckUnwindsReachesTheChatOnTheFirstClick() async throws {
        actor Checks { var count = 0; func next() -> Int { count += 1; return count } }
        let checking = ParallelGate()
        let checks = Checks()
        let done = reply([])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ], availability: {
            if await checks.next() == 1 { await checking.wait() }
            return .ready
        })
        let editor = try open(connector)
        defer { editor.close(); checking.open() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-1")
        let sending = Task { await chat.send("Tighten Clip 1") }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await checks.count >= 1 })
        await chat.send("Then trim Clip 1")
        chat.stop()
        let runOn = try #require(chat.queueRunOn)
        #if DEBUG
        let before = editor.announcements.count
        #endif
        chat.resumeQueued(binding: runOn.binding)
        checking.open()
        await sending.value
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await connector.requests.count == 2 })
        await chat.waitUntilIdle()
        #expect(chat.queueRunOn == nil && chat.quote.isEmpty)
        #expect(await connector.requests.count == 2)
        #if DEBUG
        // Nothing says the caught request stopped once Run on has started it again (TW4).
        #expect(!editor.announcements.dropFirst(before).contains { $0.hasSuffix(" stopped.") })
        #endif
    }

    @Test func aNewerCheckThatFindsTheKeyKeepsTheRowsAllow() async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done])
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        let turn = try #require(editor.project.agentThread?.turns.last)
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await chat.prepareSkillDraft(turn)?.value
        #expect(chat.skillDraftOffer(for: turn) != nil)

        // A chat request on that same binding is checked too, finds the key and asks; Not Now (#112). The newer check agrees
        // with the prepare, so the row still offers Allow and the label says the same.
        await chat.send("Trim the pause")
        let approval = try #require(chat.approvalBanner)
        await chat.respond(approval, allow: false)
        #expect(chat.skillDraftOffer(for: turn) != nil)
        #expect(chat.agentLabel.hasSuffix("billed to your key"))
        #expect(await a.requests.count == 1)
    }

    @Test func aNewerPlanCheckWithdrawsAStaleKeyProbesAllow() async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done])
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        // The app's probe is stale: it saw a key, but the CLI is on the plan now. The send's check finds the plan (#112), so
        // no row asks to allow a key and the label agrees.
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.apiKey.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        #expect(chat.approvalBanner == nil)
        let turn = try #require(editor.project.agentThread?.turns.last)
        #expect(chat.skillDraftOffer(for: turn) == nil)
        #expect(chat.agentLabel.hasSuffix("on your plan"))
    }

    /// N3 (#112): a check of another agent never replaces what the newest check of this CLI found.
    @Test func aCheckOfAnotherAgentKeepsThisCLIsCheck() async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done])
        let keyed = ScriptedConnector(id: .anthropic, replies: [done])
        let editor = try open(a)
        defer { editor.close() }
        editor.app.connectorOverride = { $0 == ConnectorID.anthropic.rawValue ? keyed : a }
        let chat = editor.agentChat
        // The app's probe is stale (a key); the send's check finds the plan, so the finished turn's row asks nothing.
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.apiKey.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        let turn = try #require(editor.project.agentThread?.turns.last)
        #expect(chat.skillDraftOffer(for: turn) == nil)

        // Another agent is checked next; Not Now. Claude Code's row still reads its own newest check.
        editor.app.set("llm.connector", .string(ConnectorID.anthropic.rawValue))
        await chat.send("Trim the pause")
        let approval = try #require(chat.approvalBanner)
        await chat.respond(approval, allow: false)
        #expect(chat.skillDraftOffer(for: turn) == nil)
        #expect(await keyed.requests.isEmpty)
    }

    /// N4 (#112), r16: while a running turn pins the agent (a question no longer does, #114), a new probe of the same CLI
    /// path that finds a key is one answer for the label and the row.
    @Test(.timeLimit(.minutes(5))) func aNewProbeWhileARunPinsTheAgentIsOneAnswerForLabelAndRow() async throws {
        let done = reply([])
        let gate = ParallelGate()
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, script: [
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let editor = try open(a)
        defer { editor.close(); gate.open() }
        let chat = editor.agentChat
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        let turn = try #require(editor.project.agentThread?.turns.last)
        let running = Task { await chat.send("Trim the pause") }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await a.requests.count == 2 })
        try #require(chat.busy)
        #expect(chat.agentLabel.hasSuffix("on your plan") && chat.skillDraftOffer(for: turn) == nil)

        // Detect runs again for that same path and finds a key: the label and the row say the same.
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.apiKey.rawValue
        #expect(chat.agentLabel.hasSuffix("billed to your key"))
        #expect(chat.skillDraftOffer(for: turn) != nil)
        gate.open()
        _ = await running.value
    }

    enum RefusedAllowEnd: CaseIterable { case bannerComesAndGoes, revert }

    /// UM1 (#112): a refused Allow's reason goes for good at the banner's next change, even when a later hold ends and the
    /// banner is gone again, and a revert drops it.
    @Test(.timeLimit(.minutes(5)), arguments: RefusedAllowEnd.allCases)
    func aRefusedAllowsReasonGoesForGood(_ end: RefusedAllowEnd) async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done, done])
        let seat = ScriptedConnector(id: .codex, authMethod: CLISignIn.apiKey.rawValue, replies: [done])
        let editor = try open(a)
        defer { editor.close() }
        editor.app.connectorOverride = { $0 == ConnectorID.codex.rawValue ? seat : a }
        let chat = editor.agentChat
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        let first = try #require(editor.project.agentThread?.turns.last)
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await chat.send("Cut the intro")
        try #require(chat.approvalBanner != nil)
        editor.app.set("llm.connector", .string(ConnectorID.codex.rawValue))
        #expect(chat.allowPriced(try #require(chat.skillDraftOffer(for: first)), row: first.id))
        try #require(chat.allowRefusalReason(row: first.id, for: first.connector, model: first.model) == AgentChatSession.agentChangedReason)

        switch end {
        case .bannerComesAndGoes:
            // Run on Codex: its check finds a key and asks; Not Now. The banner came and went, so the old reason stays gone.
            chat.resumeQueued(binding: try #require(chat.queueRunOn).binding)
            try #require(await TestDeadline.until { chat.approvalBanner != nil })
            await chat.respond(try #require(chat.approvalBanner), allow: false)
            #expect(chat.approvalBanner == nil)
        case .revert:
            let saved = editor.project
            editor.document.replaceProject(saved)
            editor.reloadFromDocument(previousProjectID: saved.id)
        }
        #expect(chat.allowRefusalReason(row: first.id, for: first.connector, model: first.model) == nil)
    }

    @Test func aRefusedAllowsReasonShowsOnlyOnTheClickedRowAndClears() async throws {
        let done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, replies: [done, done, done])
        let seat = ScriptedConnector(id: .codex, replies: [done])
        let editor = try open(a)
        defer { editor.close() }
        editor.app.connectorOverride = { $0 == ConnectorID.codex.rawValue ? seat : a }
        let chat = editor.agentChat
        editor.app.knownCLIAuthMethods["claude-code:"] = CLISignIn.plan.rawValue
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        await chat.send("Trim the pause")
        await chat.waitUntilIdle()
        let turns = try #require(editor.project.agentThread?.turns)
        try #require(turns.count == 2)
        let (first, second) = (turns[0], turns[1])

        // The CLI now bills to a key: the next send holds the thread. Settings change the agent while the banner holds, so
        // both earlier rows offer Allow for the held binding (#112).
        await a.setAuthMethod(CLISignIn.apiKey.rawValue)
        await chat.send("Cut the intro")
        try #require(chat.approvalBanner != nil)
        editor.app.set("llm.connector", .string(ConnectorID.codex.rawValue))
        let offer = try #require(chat.skillDraftOffer(for: first))
        #expect(chat.skillDraftOffer(for: second)?.binding.key == offer.binding.key)

        // The first row's Allow ends the hold as Not Now does: only that row says why.
        #expect(chat.allowPriced(offer, row: first.id))
        #expect(chat.allowRefusalReason(row: first.id, for: first.connector, model: first.model) == AgentChatSession.agentChangedReason)
        #expect(chat.allowRefusalReason(row: second.id, for: second.connector, model: second.model) == nil)

        // Save as skill on that row moves on to the price, and the reason has been read.
        await chat.prepareSkillDraft(first)?.value
        #expect(chat.allowRefusalReason(row: first.id, for: first.connector, model: first.model) == nil)
    }

    @Test func anUnavailableCheckThatChangedTheBillingStillGatesTheComposer() async throws {
        actor Checks { var count = 0; func next() -> Int { count += 1; return count } }
        let checks = Checks()
        let notDone = reply([], done: false), done = reply([])
        let a = ScriptedConnector(authMethod: CLISignIn.plan.rawValue, script: [
            { _, model in RawCompletion(object: notDone, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ], availability: {
            // The send's own check passes; the step boundary's check finds the CLI gone.
            await checks.next() > 1 ? .unavailable(reason: "Claude Code stopped.") : .ready
        })
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        // No probe yet, so the chat was admitted with "billing unknown"; its check finds the plan (#112).
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        guard case .unavailable = chat.status else { Issue.record("Expected Unavailable, got \(chat.status)"); return }
        #expect(chat.connectorDisabledReason != nil)
    }

    /// r16 (decision 1): a question ends its turn (#114), so a question alone keeps nothing busy: there is no Stop to offer,
    /// the agent is free, and the card stays answerable.
    @Test func aQuestionAloneOffersNoStopAndLeavesTheCardAnswerable() async throws {
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])])
        ])
        let editor = try open(ScriptedConnector(replies: [asking]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the open clip")
        #expect(!chat.openQuestions.isEmpty && !chat.isRunning)
        #expect(!chat.stopAvailable && chat.agentChangeReason == nil)
        #expect(chat.answerableQuestions.count == 1)
    }

    @Test func aSettingsChangeWhileBusyKeepsTheLabelsAndGatesOnThePinnedAgent() async throws {
        actor Gate {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
            func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
        }
        let gate = Gate()
        let done = reply([])
        let a = ScriptedConnector(id: .ollama, script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let editor = try open(a)
        defer { editor.close() }
        // A local server chats only with a chosen model (#139).
        editor.app.set("llm.model.ollama", .string("local-chat"))
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the open clip") }
        try #require(await TestDeadline.until(timeout: .seconds(30)) { await !a.requests.isEmpty })
        let label = chat.agentLabel
        let key = chat.gateBinding?.key

        // Settings moves the local server to another machine while the request runs: the pinned agent's labels and gates
        // stand, and a follow-up joins it (#112).
        editor.app.set("llm.baseUrl.ollama", .string("http://192.168.1.20:11434"))
        #expect(chat.agentLabel == label && chat.gateBinding?.key == key)
        #expect(chat.disabledReason == nil)
        await chat.send("Trim the pause")
        await gate.open()
        await running.value
        await chat.waitUntilIdle()
        #expect(await a.requests.count == 2)

        // Idle: the replacement's gate applies.
        #expect(chat.disabledReason == "For chat, use a server on this Mac or choose another connector.")
    }

    /// r16 (decision 1): a later request on the question's clip closes it. Its card stays under its turn, disabled with why,
    /// and an answer from it sends nothing.
    @Test func aClosedQuestionsCardSaysWhyAndSendsNothing() async throws {
        let asking: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])])
        ])
        let connector = ScriptedConnector(replies: [asking, reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the open clip")
        let asked = try #require(chat.turns.last)
        #expect(chat.openQuestions.count == 1)
        await chat.send("Trim the pause")
        await chat.waitUntilIdle()
        #expect(chat.openQuestions.isEmpty)
        let card = try #require(chat.questionCard(for: asked))
        #expect(chat.questionReason(for: card) == "A later request came after this question.")
        #expect(!(await chat.answer("Crisp", to: card.turn)))
        #expect(await connector.requests.count == 2)
        #expect(chat.quote.isEmpty)
    }

    @Test func oneStopReachesIdleSoThePickerIsFreeAndTheFollowerWaitsForRunOn() async throws {
        actor Gate {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
            func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
        }
        let gate = Gate()
        let done = reply([])
        let a = ScriptedConnector(script: [
            { _, model in await gate.wait(); return RawCompletion(object: done, model: model, stop: .complete) },
            { _, model in RawCompletion(object: done, model: model, stop: .complete) },
        ])
        let editor = try open(a)
        defer { editor.close() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the open clip") }
        try #require(await TestDeadline.until(timeout: .seconds(90)) { await !a.requests.isEmpty })
        await chat.send("Trim the pause")
        #expect(chat.agentChangeReason == AgentChatViewModel.agentRunningReason)

        // One Stop (#112): the running request stops, its follower waits saved behind Run on, and the picker is free.
        chat.stop()
        await gate.open()
        await running.value
        await chat.waitUntilIdle()
        #expect(await a.requests.count == 1)
        #expect(chat.agentChangeReason == nil)
        #expect(chat.queueRunOn != nil)
        #expect(chat.queuedBubbles.map(\.text) == ["Trim the pause"])
    }

    @Test func aModeChosenBeforeTheThreadExistsIsTheNewThreadsMode() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([])]))
        defer { editor.close() }
        let chat = editor.agentChat
        #expect(editor.project.agentThread == nil)
        chat.setMode(.claude)
        await chat.send("Tighten the open clip")
        await chat.waitUntilIdle()
        #expect(editor.project.agentThread?.mode == .claude)
    }

    @Test func aPricedActionIsDisabledWhenTheChatHasNowhereDurableForItsReceipt() throws {
        func queued(_ count: Int) -> [AgentTurn] {
            (0..<count).map { AgentTurn(id: "q\($0)", createdAt: Date(timeIntervalSince1970: 0), request: .init(text: "Tighten clip \($0)"),
                                        connector: "claude-code", model: "fixture", state: .queued) }
        }
        let full = try open(ScriptedConnector(replies: []), savedThread: .init(id: "full", turns: queued(AgentThreadWire.maxTurns)))
        defer { full.close() }
        // Every row is a queued request and there's no room for a kept receipt row: a priced action waits, before any charge.
        #expect(full.agentChat.receiptRoomReason == AgentChatSession.chatFullReason)
        let roomy = try open(ScriptedConnector(replies: []), savedThread: .init(id: "roomy", turns: queued(AgentThreadWire.maxTurns - 1)))
        defer { roomy.close() }
        #expect(roomy.agentChat.receiptRoomReason == nil)
    }

    #if DEBUG
    @Test func aFirstReceiptKeepsItsLiveRowWhenTheRecordingIsMissing() async throws {
        let editor = try open(ScriptedConnector(replies: []), savedThread: savedQueue(["Saved A"]), demo: false)
        defer { editor.close() }
        editor.mediaLookupForTests = { _ in throw CocoaError(.fileNoSuchFile) }
        editor.schedulePreviewUpdate(mediaChanged: true)
        await editor.waitForPendingPreviewForAudit()
        try #require(editor.mediaMissing)
        let receipt = AgentTurn.Event(kind: .bought, undoName: "$0.03", target: "Learning for music-bed", at: Date())
        let charged = AgentTurns.recordCharge(receipt, sourceTurnId: "gone", in: editor.project, mode: .propose)
        let live = try #require(charged.agentThread?.turns.first { $0.events.contains(receipt) })
        try #require(editor.mergeChatRows(of: charged, name: "Record chat purchase"))
        #expect(editor.project.agentThread?.turns.map(\.id) == [live.id, "t1"])
    }
    #endif

    @Test func aLearningReceiptNeverLandsOnAQueuedRowSoRemovingItKeepsTheSpend() throws {
        var kept = AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 0), request: .init(text: "Keep the first invented beat."),
                             connector: "claude-code", model: "fixture", summary: "Kept it.", state: .kept)
        kept.completedAt = kept.createdAt
        let queued = AgentTurn(id: "t2", createdAt: Date(timeIntervalSince1970: 1), request: .init(text: "Tighten the open clip"),
                               connector: "claude-code", model: "fixture", state: .queued)
        let editor = try open(ScriptedConnector(replies: []), savedThread: .init(id: "reopened", turns: [kept, queued]))
        let chat = editor.agentChat
        let cap = Decimal(editor.app.settings.clipsAutopilot.capUSD)
        // The learning's source turn aged out of the history; the last row is a queued request.
        chat.recordLearningCharge(project: editor.project.id, turnID: "aged-out", skill: "Tighten", usd: Decimal(string: "0.05")!)
        #expect(chat.removeQueued(id: "t2"))
        let project = editor.project
        editor.close()
        let reopened = EditorModel(document: VoxClipDocument(project: project, demo: true), app: editor.app, preview: DemoPreviewEngine())
        defer { reopened.close() }
        #expect(reopened.videoSpendBudget.remaining == cap - Decimal(string: "0.05")!)
    }

    /// KK4 / WRITABILITY2 and KK5: the skill price and the row's Allow use the same write reason as the final confirmation.
    @Test func theSkillPriceAndAllowWaitWhileTheProjectCantBeWritten() async throws {
        let connector = ScriptedConnector(authMethod: CLISignIn.apiKey.rawValue, replies: [reply([])])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let at = Date(timeIntervalSince1970: 1_795_790_000)
        var finished = AgentTurn(id: "turn-priced", createdAt: at, request: .init(text: "Tighten on a key"), connector: "claude-code",
                                 model: "fixture", state: .kept)
        finished.completedAt = at
        await chat.send("Tighten the open clip")
        guard case .approvalRequired = chat.status else { Issue.record("Expected key approval, got \(chat.status)"); return }
        editor.mediaUnreadable = true
        let offer = try #require(chat.skillDraftOffer(for: finished))
        #expect(chat.allowPriced(offer, row: finished.id) == false)
        #expect(chat.keyApproved(offer.binding) == false)
        #expect(chat.skillDraftPriceReason == EditorModel.chatRecordingMissingReason)
    }

    @Test func declinedKeyKeepsTheReopenedSkillDraftDisabled() async throws {
        let model = "claude-sonnet-5-5"
        var finished = AgentTurn(id: "previous", createdAt: Date(timeIntervalSince1970: 0),
                                 request: .init(text: "Keep the first invented beat."), connector: ConnectorID.anthropic.rawValue,
                                 model: model, summary: "Kept the first invented beat.", state: .kept)
        finished.completedAt = finished.createdAt
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([])])
        let editor = try open(connector, savedThread: .init(id: "reopened", turns: [finished]))
        defer { editor.close() }
        editor.app.set("llm.model.anthropic", .string(model))
        let chat = editor.agentChat
        await chat.send("Keep the next invented beat.")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected inline API-key approval"); return }
        await chat.respond(approval, allow: false)
        let reason = chat.skillDraftReason(for: finished)
        let attempt = chat.prepareSkillDraft(finished)
        await attempt?.value
        let quoted = chat.skillDraftQuote != nil
        chat.confirmSkillDraft()
        #expect(reason == "Approve this key for the thread to draft a skill.")
        #expect(!quoted)
        #expect(await connector.requests.isEmpty)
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

    /// #114 round 8: switching provider after a question keeps it. The card stays answerable, the question's turn stays as
    /// it ended, and the answer goes to the newly selected connector with the question it answers.
    @Test func switchingProviderKeepsTheQuestionForTheNewConnector() async throws {
        let connector = ScriptedConnector(replies: [Self.openingQuestion])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(chat.turns.last)
        let original = chat.provider?.id
        let others = chat.providers.filter { $0.id != original && AgentChatViewModel.supports($0) }
        let replacement = try #require(others.first { chat.providerReason($0) == nil })
        let next = ScriptedConnector(replies: [Self.doneReply])
        editor.app.connectorOverride = { _ in next }
        chat.selectProvider(replacement)
        #expect(chat.provider?.id == replacement.id)
        #expect(chat.turns.last == asked)
        #expect(chat.reviewQuestion?.text == "Open on the result?")
        #expect(chat.questionReason(for: asked) == nil)

        await chat.answer("Yes")
        #expect(await connector.requests.count == 1)
        let sent = await next.requests
        #expect(sent.count == 1)
        #expect(sent.first?.instruction.contains("You asked: “Open on the result?” My answer: Yes") == true)
        #expect(chat.turns.first { $0.id == asked.id } == asked)
    }

    /// #114 round 8: changing the model after a question keeps it open; nothing about the question's turn changes.
    @Test func changingTheModelKeepsTheQuestion() async throws {
        let editor = try open(ScriptedConnector(replies: [Self.openingQuestion]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(chat.turns.last)
        let provider = try #require(chat.provider)
        let current = editor.app.effectiveModel(for: provider)
        let other = try #require(provider.models.first { $0.id != current && !editor.app.modelUnavailable($0.id, for: provider) })
        editor.app.chooseModel(other.id, for: provider)
        #expect(chat.turns.last == asked)
        #expect(chat.reviewQuestion?.text == "Open on the result?")
        #expect(chat.questionReason(for: asked) == nil)
    }

    /// #114 round 8: a question ends its turn, so the editor's project holds it ended at once, with its transcript. Leaving
    /// or quitting saves it as it is; nothing is left running.
    @Test func aQuestionTurnIsSavedEnded() async throws {
        let editor = try open(ScriptedConnector(replies: [Self.openingQuestion]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(editor.project.agentThread?.turns.last)
        #expect(asked.state != .running)
        #expect(asked.completedAt != nil)
        #expect(asked.summary == "Before I start: Open on the result?")
        #expect(chat.runningTurnIDs.isEmpty)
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

    @Test func aFullChatRefusalDuringPreflightIsQuotedWithItsText() async throws {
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
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.workingRows.count >= 1 })
        // The CLI switches to a key: Clip 2 is admitted, then its preflight can't save it to wait for approval.
        await connector.setAuthMethod("api_key")
        chat.aim = .clip("fq-clip-2")
        chat.draft = "Tighten Clip 2"
        await chat.submitDraft()
        try #require(await TestDeadline.until { !chat.quote.isEmpty })
        // Refused after the chat accepted it, so it is quoted with its reason, never pushed into the composer (#112).
        let refusal = AgentChatSession.chatFullReason
        #expect(chat.quote.map(\.request.text) == ["Tighten Clip 2"] && chat.quote.first?.reason == refusal)
        #expect(chat.draft.isEmpty)

        release.open()
        await running.value
        await chat.waitUntilIdle()
        // Clip 1's finish doesn't clear the quote.
        #expect(chat.quote.map(\.request.text) == ["Tighten Clip 2"])
        #expect(await !connector.requests.contains { Self.currentPromptMessage($0.instruction).contains("Tighten Clip 2") })
    }

    /// Parks connector checks made after `arm()` until `open()`.
    private final class ArmedGate: Sendable {
        private let armed = Mutex(false)
        let gate = ParallelGate()
        func arm() { armed.withLock { $0 = true } }
        func open() { gate.open() }
        func check() async { if armed.withLock({ $0 }) { await gate.wait() } }
    }

    /// A chat whose 200 rows are all pending, on a CLI billed to a key: a request's preflight asks for spending approval,
    /// can't save the request to wait, and refuses it.
    /// 200 protected rows on an API key. With `lastRowQueued`, the last is a saved queued request, so the chat opens
    /// waiting for Resume and a new send is refused at admission, before anything is sent.
    private func fullChatOnAKey(gate: ArmedGate? = nil, lastRowQueued: Bool = false, onPlan: Bool = false) throws
        -> (EditorModel, AgentChatViewModel, ScriptedConnector) {
        let connector = ScriptedConnector(authMethod: onPlan ? "plan" : "api_key", script: [], availability: {
            await gate?.check()
            return .ready
        })
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        var project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/five-questions.voxclip")))
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: (1...200).map { index in
            AgentTurn(id: "t\(index)", createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: "Earlier request \(index)"),
                      connector: "claude-code", model: "default", state: lastRowQueued && index == 200 ? .queued : .pending)
        })
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        return (editor, editor.agentChat, connector)
    }

    @Test func aRefusalAfterAcceptanceIsQuotedWholeAndEditBringsItBack() async throws {
        let (editor, chat, connector) = try fullChatOnAKey()
        defer { editor.close() }
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        chat.draft = "Tighten the open clip"
        chat.attachSelection([captions], adding: true)
        let aim = chat.currentAim
        await chat.submitDraft()
        try #require(await TestDeadline.until { !chat.quote.isEmpty })

        let entry = try #require(chat.quote.first)
        #expect(entry.reason == AgentChatSession.chatFullReason && chat.draft.isEmpty)
        #expect(chat.editQuoted(key: entry.key))
        #expect(chat.draft == "Tighten the open clip")
        #expect(chat.attachments == [captions])
        #expect(chat.aim == aim)
        #expect(await connector.requests.isEmpty)
    }

    @Test func aFullChatQuotesTheRequestEvenWithAFreeSlotAndEditBringsItBackWhole() async throws {
        // On the plan nothing waits for approval: the request starts at once, and the chat can't hold its row.
        let (editor, chat, connector) = try fullChatOnAKey(onPlan: true)
        defer { editor.close() }
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        chat.draft = "Tighten the open clip"
        chat.attachSelection([captions], adding: true)
        let aim = chat.currentAim
        await chat.submitDraft()
        try #require(await TestDeadline.until { !chat.quote.isEmpty })

        let entry = try #require(chat.quote.first)
        #expect(entry.reason == AgentChatSession.chatFullReason && chat.draft.isEmpty)
        #expect(chat.editQuoted(key: entry.key) && chat.quote.isEmpty)
        #expect(chat.draft == "Tighten the open clip")
        #expect(chat.attachments == [captions])
        #expect(chat.aim == aim)
        #expect(await connector.requests.isEmpty)
        // Its saved queued row went with it: no request is both quoted and saved.
        #expect(!(editor.project.agentThread?.turns ?? []).contains { $0.request.text == "Tighten the open clip" })
    }

    @Test func aHandEditTheFullChatCantLogStillAppliesAndSaysWhyOnce() async throws {
        let editor = try open(ScriptedConnector(replies: [reply([proposal("Result", word: 14)])]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Make a clip")
        let clip = try #require(editor.project.edits.clips.first { $0.title == "Result" })
        let wordID = try #require(clip.parts?.first?.startWordId)
        #expect(editor.setScope(clip.id))
        // A queued request keeps its whole text through every save; the chat is a hand edit short of full.
        var project = editor.project
        var thread = try #require(project.agentThread)
        for index in thread.turns.indices { thread.turns[index].steps = [] }
        let waiting = AgentTurn(id: "waiting", createdAt: Date(timeIntervalSince1970: 1_795_790_000),
                                request: .init(text: "Plan clip two. " + String(repeating: "Check the pacing. ", count: 96_000)),
                                connector: "claude-code", model: "fixture", state: .queued)
        thread.turns.append(waiting)
        let room = AgentThreadWire.maxBytes - 120 - (try AgentThreadWire.size(thread))
        try #require(room >= 0)
        thread.turns[thread.turns.count - 1].request.text += String(repeating: "x", count: room)
        project.agentThread = thread
        #expect(editor.replace(project, name: "Fill the chat", fromAgentChat: true) != nil)

        editor.apply(.correct(id: wordID, text: "First"), name: "Correct spelling")
        #expect(editor.project.edits.corrections[wordID] == "First")
        #expect(editor.chatHistoryNotice == AgentChatSession.chatFullReason)
        #expect(!(editor.project.agentThread?.turns ?? []).contains { $0.events.contains { $0.kind == .hand } })
        editor.apply(.correct(id: wordID, text: "Second"), name: "Correct spelling")
        #expect(editor.project.edits.corrections[wordID] == "Second")
        #expect(editor.chatHistoryNotice == AgentChatSession.chatFullReason)
    }

    @Test func anImmediateRefusalGoesBackIntoAnEmptyComposerWhole() async throws {
        let (editor, chat, connector) = try fullChatOnAKey(lastRowQueued: true)
        defer { editor.close() }
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        chat.draft = "Tighten the open clip"
        chat.attachSelection([captions], adding: true)
        let aim = chat.currentAim
        await chat.submitDraft()

        // Refused before the chat accepted it (#112): the reason shows on the line and the whole request is back.
        #expect(chat.notice == AgentChatSession.chatFullReason && chat.quote.isEmpty)
        #expect(chat.draft == "Tighten the open clip")
        #expect(chat.attachments == [captions])
        #expect(chat.aim == aim)
        #expect(await connector.requests.isEmpty)
    }

    @Test func aRefusalNeverMixesItsPayloadIntoAnotherDraft() async throws {
        let gate = ArmedGate()
        let (editor, chat, connector) = try fullChatOnAKey(gate: gate)
        defer { editor.close(); gate.open() }
        let captions = AgentTurn.Context(kind: .panel, panel: "captions")
        let music = AgentTurn.Context(kind: .panel, panel: "music")
        chat.draft = "Tighten the open clip"
        chat.attachSelection([captions], adding: true)
        gate.arm()
        let sending = Task { await chat.submitDraft() }
        // While the request is still checking its connector, the creator attaches something else to the empty composer.
        try #require(await TestDeadline.until { chat.draft.isEmpty && chat.attachments.isEmpty })
        chat.attachSelection([music], adding: true)
        gate.open()
        await sending.value
        try #require(await TestDeadline.until { !chat.quote.isEmpty })

        #expect(chat.draft.isEmpty)
        #expect(chat.attachments == [music])
        let entry = try #require(chat.quote.first)
        #expect(entry.request.text == "Tighten the open clip" && entry.reason == AgentChatSession.chatFullReason)
        // The composer holds an attachment: Edit stays visible but disabled, with its reason, and moves nothing.
        #expect(chat.quoteEditReason == AgentChatViewModel.editBlockedReason)
        #expect(!chat.editQuoted(key: entry.key) && chat.attachments == [music])
        #expect(await connector.requests.isEmpty)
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
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.workingRows.count >= 1 })
        await chat.send("Follow-up on Clip 1")

        // Refused at once, and the composer holds only the aim the request itself kept: the whole request comes back into
        // it, with the reason on the line (#112).
        #expect(chat.notice == AgentChatSession.chatFullReason && chat.draft == "Follow-up on Clip 1" && chat.quote.isEmpty)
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
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.workingRows.count >= 1 })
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

    /// #110's card acts on one change while another clip's turn runs: Keep, Revise and Undo stay on for Clip 1's change, the
    /// change a running Revise targets waits and reads Revising, and Clip 1's Undo survives the other turns finishing.
    @Test func changeCardActsOnOneChangeWhileAnotherClipsTurnRuns() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2", clip3 = "fq-clip-3"
        let entered = Mutex(0)
        let bothIn = ParallelGate()
        let release = ParallelGate()
        let clip1Reply = reply([call("propose_timeline", ["clipId": .string(clip1), "reason": .string("Speed up Clip 1"),
                                                          "speed": .object(["rate": .number(1.15)])])])
        let clip2Reply = reply([call("propose_timeline", ["clipId": .string(clip2), "reason": .string("Speed up Clip 2"),
                                                          "speed": .object(["rate": .number(1.2)])])])
        let idle = reply([])
        let step: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            if message.contains("Slow it a little") || message.contains("Warm Clip 3") {
                if entered.withLock({ n -> Int in n += 1; return n }) == 2 { bothIn.open() }
                await release.wait()
                return .init(object: idle, model: model, stop: .complete)
            }
            return .init(object: message.contains("Speed up Clip 1") ? clip1Reply : clip2Reply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); release.open() }
        let chat = editor.agentChat
        chat.aim = .clip(clip1)
        await chat.send("Speed up Clip 1")
        chat.aim = .clip(clip2)
        await chat.send("Speed up Clip 2")
        let t1 = try #require(chat.turns.first { $0.request.text == "Speed up Clip 1" })
        let t2 = try #require(chat.turns.first { $0.request.text == "Speed up Clip 2" })
        let change1 = try #require(t1.changes.first), change2 = try #require(t2.changes.first)

        chat.aim = .change(t2.id, change: change2.id)
        let revising = Task { await chat.send("Slow it a little") }
        try #require(await TestDeadline.until { chat.workingRows.count >= 1 })
        chat.aim = .clip(clip3)
        await chat.send("Warm Clip 3")
        await bothIn.wait()

        let row1 = try #require(chat.reviewRows.first { $0.turnID == t1.id })
        let row2 = try #require(chat.reviewRows.first { $0.turnID == t2.id })
        #expect(row2.displayState == .revising)
        #expect(row1.displayState != .revising)
        #expect(chat.keepCardReason(row1) == nil)
        #expect(chat.reviseCardReason(row1) == nil)
        #expect(chat.undoReason(t1.id, change: change1.id) == nil)
        #expect(chat.keepCardReason(row2) == "Stop the running turn to change this proposal.")
        #expect(chat.undoReason(t2.id, change: change2.id) != nil)

        chat.undo(t1.id, change: change1.id)
        #expect(editor.project.agentThread?.turns.first { $0.id == t1.id }.map { $0.reviewState(for: change1) } == .undone)
        release.open()
        await revising.value
        try #require(await TestDeadline.until { !chat.isRunning })
        let after = try #require(editor.project.agentThread?.turns.first { $0.id == t1.id })
        #expect(after.reviewState(for: try #require(after.changes.first)) == .undone)
        #expect(after.changes.first?.decidedAt != nil)
    }

    /// A turn steered from Clip 1 onto Clip 2 still owns its Clip 1 change: its card waits with the running-turn reason, and
    /// so does an Undo Both that would take that change along. Another turn's own change on Clip 1 stays editable, and the
    /// steered turn saves everything it made.
    @Test func aSteeredTurnsOwnCardWaitsUntilTheTurnEnds() async throws {
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let secondIn = ParallelGate(), releaseSecond = ParallelGate(), steeredIn = ParallelGate(), releaseSteered = ParallelGate()
        func speed(_ clip: String, _ rate: Double) -> JSONValue {
            call("propose_timeline", ["clipId": .string(clip), "reason": .string("Speed"), "speed": .object(["rate": .number(rate)])])
        }
        let pace = reply([speed(clip1, 1.1)])
        let warm = reply([call("propose_timeline", ["clipId": .string(clip1), "reason": .string("Warm"),
                                                    "look": .object(["id": .string("softSkin"), "amount": .number(60)])])])
        let faster = reply([speed(clip1, 1.2)], done: false)
        let looking = reply([], done: false)
        let second = reply([speed(clip2, 1.15)])
        let calls = Mutex(0)
        let step: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            if message.contains("Set the pace") { return .init(object: pace, model: model, stop: .complete) }
            if message.contains("Warm the look") { return .init(object: warm, model: model, stop: .complete) }
            if request.instruction.contains("Now Clip 2") {
                steeredIn.open()
                await releaseSteered.wait()
                return .init(object: second, model: model, stop: .complete)
            }
            if calls.withLock({ $0 += 1; return $0 }) == 1 { return .init(object: faster, model: model, stop: .complete) }
            secondIn.open()
            await releaseSecond.wait()
            return .init(object: looking, model: model, stop: .complete)
        }
        let editor = try openFiveQuestions(ScriptedConnector(script: Array(repeating: step, count: 6)))
        defer { editor.close(); releaseSecond.open(); releaseSteered.open() }
        let chat = editor.agentChat
        func turn(_ text: String) throws -> AgentTurn { try #require(editor.project.agentThread?.turns.first { $0.request.text == text }) }
        func card(_ text: String) throws -> AgentChatViewModel.ReviewRow {
            let id = try turn(text).id
            return try #require(chat.reviewRows.first { $0.turnID == id })
        }
        chat.aim = .clip(clip1)
        await chat.send("Set the pace")
        await chat.send("Warm the look")
        let running = Task { await chat.send("Speed it up more") }
        await secondIn.wait()
        await chat.send("Now Clip 2", steer: true, aim: .clip(clip2))
        releaseSecond.open()
        await steeredIn.wait()

        let own = try card("Speed it up more")
        #expect(chat.keepCardReason(own) == "Stop the running turn to change this proposal.")
        #expect(chat.reviseCardReason(own) == "Stop the running turn to undo a change.")
        #expect(chat.undoReason(own.turnID, change: own.change.id) == "Stop the running turn to undo a change.")
        chat.keepChangeCard(own)
        chat.undo(own.turnID, change: own.change.id)
        #expect(try turn("Speed it up more").state == .running)

        // Undoing the earlier pace would take the running turn's speed along: its confirmation waits.
        let paceRow = try card("Set the pace")
        let both = try AgentTurns.planUndo(editor.project, turnId: paceRow.turnID, changeId: paceRow.change.id)
        #expect(both.requiresConfirmation)
        #expect(chat.undoConfirmReason(both) == "Stop the running turn to undo a change.")
        chat.applyUndo(both)
        #expect(try turn("Speed it up more").state == .running)
        #expect(try turn("Set the pace").changes.first?.state == .applied)

        // The look on Clip 1 belongs to a finished turn and overlaps nothing: it stays editable.
        let look = try card("Warm the look")
        #expect(chat.keepCardReason(look) == nil)
        chat.undo(look.turnID, change: look.change.id)
        #expect(try turn("Warm the look").changes.first?.state == .undone)

        releaseSteered.open()
        _ = await running.value
        try #require(await TestDeadline.until { !chat.isRunning })
        #expect(try turn("Speed it up more").state == .pending)
        #expect(try turn("Speed it up more").changes.count == 2)
        #expect(chat.undoReason(own.turnID, change: own.change.id) == nil)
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
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.workingRows.count >= 1 })
        chat.aim = .clip(clip3)
        await chat.send("Edit Clip 3")
        await bothIn.wait()
        release.open()
        await running.value
        await chat.waitUntilIdle()

        let elapsed = startedAt.duration(to: .now)
        #expect(elapsed < .seconds(30))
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


    /// r16 (decision 1): a card answers on its own question's scope. With no chip and Clip 2 the active tab, Clip 1's card
    /// sends to Clip 1 and leaves the composer without a chip.
    @Test func withNoChipAndClipTwoActiveClipOnesCardSendsToClipOne() async throws {
        let qReply: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let connector = ScriptedConnector(replies: [qReply, reply([])])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-1")
        await chat.send("Tighten Clip 1")
        let card = try #require(chat.openQuestions.first)
        chat.aim = nil
        #expect(editor.setScope("fq-clip-2"))
        #expect(await chat.answer("Crisp", to: card.turn))
        await chat.waitUntilIdle()
        #expect(chat.openQuestions.isEmpty)
        #expect(chat.aim == nil)
        #expect(chat.turns.last?.request.aim == .clip("fq-clip-1"))
        #expect(await connector.requests.last?.instruction.contains("You asked: \u{201C}Pick a tone\u{201D} My answer: Crisp") == true)
    }

    /// r16 (decision 1): another clip's run leaves a question open and answerable. While Clip 2 runs, Clip 1's card has no
    /// reason and counts in the inbox, and its answer goes out at once on Clip 1 beside Clip 2's run.
    @Test(.timeLimit(.minutes(5))) func clipOnesQuestionStaysAnswerableWhileClipTwoRuns() async throws {
        let qReply: JSONValue = .object([
            "say": .string("Which tone?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let okReply = reply([])
        let clip2In = ParallelGate(), releaseClip2 = ParallelGate()
        let asked = Mutex(false)
        let step: ScriptedConnector.Reply = { request, model in
            let message = Self.currentPromptMessage(request.instruction)
            if message.contains("Tighten Clip 1"), !asked.withLock({ was -> Bool in defer { was = true }; return was }) {
                return .init(object: qReply, model: model, stop: .complete)
            }
            if message.contains("Polish Clip 2") { clip2In.open(); await releaseClip2.wait() }
            return .init(object: okReply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseClip2.open() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-1")
        await chat.send("Tighten Clip 1")
        let card = try #require(chat.openQuestions.first)
        chat.aim = .clip("fq-clip-2")
        let running = Task { await chat.send("Polish Clip 2") }
        await clip2In.wait()
        #expect(chat.questionReason(for: card) == nil)
        #expect(chat.needsYouCount == 1)
        // r17 (R8, P9): Clip 2's running row is now the last turn, and Clip 1's question turn stays open in the transcript with
        // its card, rather than folding into its history line.
        let askedTurn = try #require(chat.turns.first { AgentChatSession.TurnKey($0) == card.turn })
        #expect(askedTurn.id != chat.turns.last?.id)
        #expect(chat.transcriptShowsOpen(askedTurn))
        #expect(chat.questionCard(for: askedTurn) != nil)
        let view = try String(contentsOfFile: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoxClip/AgentChatView.swift").path, encoding: .utf8)
        #expect(view.contains("if chat.transcriptShowsOpen(turn) {"))
        #expect(await chat.answer("Crisp", to: card.turn))
        try #require(await TestDeadline.until { await connector.requests.count == 3 })
        #expect(await connector.requests.last?.instruction.contains("My answer: Crisp") == true)
        releaseClip2.open()
        _ = await running.value
        await chat.waitUntilIdle()
        #expect(chat.openQuestions.isEmpty)
        #expect(chat.turns.contains { $0.request.text == "Crisp" && $0.request.aim == .clip("fq-clip-1") })
    }

    /// r17 (TESTS3 twin): questions with the same words on two clips each keep their own card and spoken clip label, and
    /// both answer, in either order: each answer goes to its own clip with its own "You asked:", and then nothing is open.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true])
    func duplicateQuestionsOnDifferentClipsAnswerEachOnItsOwnClip(reverse: Bool) async throws {
        let qReply: JSONValue = .object([
            "say": .string("Pick a tone."), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Pick a tone"), "answers": .array([.string("Crisp"), .string("Warm")])]),
        ])
        let okReply = reply([])
        let step: ScriptedConnector.Reply = { request, model in
            let answered = Self.currentPromptMessage(request.instruction).contains("You asked:")
            return .init(object: answered ? okReply : qReply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: Array(repeating: step, count: 4))
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-1")
        await chat.send("Ask Clip 1")
        chat.aim = .clip("fq-clip-2")
        await chat.send("Ask Clip 2")
        chat.clearAim()
        // Both questions are open before either is answered; a slow run fails here rather than indexing a missing card.
        try #require(await TestDeadline.until(timeout: .seconds(30)) { chat.openQuestions.count == 2 })
        let cards = chat.openQuestions
        try #require(cards.map { chat.scopeLabel($0.scope) } == ["Clip 1", "Clip 2"])
        #expect(chat.answerableQuestions.count == 2)
        #if DEBUG
        let asks = editor.announcements.filter { $0.hasSuffix(": Pick a tone") }
        #expect(asks.count == 2)
        #expect(asks.first?.contains(" asks about Clip 1: ") == true)
        #expect(asks.last?.contains(" asks about Clip 2: ") == true)
        #endif
        let order = reverse ? [(cards[1], "Warm"), (cards[0], "Crisp")] : [(cards[0], "Crisp"), (cards[1], "Warm")]
        for (card, answer) in order {
            #expect(await chat.answer(answer, to: card.turn))
            await chat.waitUntilIdle()
            let sent = await connector.requests.last?.instruction ?? ""
            #expect(sent.contains("You asked: “Pick a tone” My answer: \(answer)"))
            let row = try #require(chat.turns.last { $0.request.text == answer })
            #expect(row.request.aim == card.scope.clipID.map { AgentAim.clip($0) })
        }
        #expect(chat.openQuestions.isEmpty)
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

        // Clip 2 runs and completes in parallel; another clip's turn leaves Clip 1's question open and answerable (r16).
        chat.aim = .clip(clip2)
        await chat.send("Polish Clip 2")
        await chat.waitUntilIdle()
        #expect(chat.turns.contains { $0.request.text == "Polish Clip 2" && $0.state == .kept })
        #expect(chat.openQuestions.count == 1)
        #expect(chat.needsYouCount == 1)

        // Answer Question 1 from its card: the chip on Clip 2 stays, and the answer goes to Clip 1.
        let card = try #require(chat.openQuestions.first)
        #expect(await chat.answer("Crisp", to: card.turn))
        await chat.waitUntilIdle()
        #expect(chat.openQuestions.isEmpty)
        #expect(chat.needsYouCount == 0)
        #expect(chat.aim == .clip(clip2))
        #expect(chat.turns.last?.request.aim == .clip(clip1))

        // Then the /skill on Clip 1 runs as its own turn (r16: a skill sent after the answer, never as one).
        chat.aim = .clip(clip1)
        await chat.send("/\(skill.name)", skill: skill)
        await chat.waitUntilIdle()
        #expect(chat.queuedBubbles.isEmpty)
        #expect(chat.turns.last?.request.skill == skill)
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
        // 1. A question on the earlier clip -> question label must be Clip 1.
        chat.aim = .clip(earlyID)
        await chat.send("Ask early clip")
        let asked = try #require(chat.openQuestions.first)
        #expect(chat.scopeLabel(asked.scope) == "Clip 1")

        // 2. Start a running turn on the later clip -> Working row must be Clip 2.
        chat.aim = .clip(lateID)
        let running = Task { await chat.send("Work late clip") }
        await lateRunning.wait()
        let lateRow = try #require(chat.workingRows.first)
        #expect(lateRow.scopeLabel == "Clip 2")

        // 3. Queue a follow-up and a skill on the later clip -> both Queued rows must be Clip 2. r16: a skill queues only
        // behind a running same-clip turn (#114), so the earlier clip's label is the question's.
        await chat.send("Follow up late clip")
        let lateQueued = try #require(chat.queuedBubbles.first { $0.text == "Follow up late clip" })
        #expect(lateQueued.scopeLabel == "Clip 2")
        #expect(lateQueued.workingRowLabel == "Queued · Clip 2")

        let library = SkillLibrary.load(shared: try SharedResources.locate().root, data: dataRoot)
        let skill = try #require(library.entries.first { $0.resolved != nil }?.resolved)
        await chat.send("/\(skill.name)", skill: skill)
        let lateSkill = try #require(chat.queuedBubbles.first { $0.skillName == skill.name })
        #expect(lateSkill.scopeLabel == "Clip 2")
        #expect(lateSkill.workingRowLabel == "Queued · Clip 2")
        #expect(chat.openQuestions.map { chat.scopeLabel($0.scope) } == ["Clip 1"])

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

    /// #135: Chat and Changes share one activity list. Two clips run, a same-clip request waits once, and Clip 1 stays
    /// while Clip 2 runs. × removes that waiting row and moves focus to a row that is still there.
    @Test func oneActivityListOwnsEachRequestOnce() async throws {
        let entered = Mutex(0)
        let bothIn = ParallelGate()
        let releaseClip1 = ParallelGate()
        let releaseClip2 = ParallelGate()
        let okReply = reply([])
        let connector = ScriptedConnector(script: (0..<4).map { _ in
            { request, model in
                let message = Self.currentPromptMessage(request.instruction)
                if message.contains("First on Clip 1") {
                    if entered.withLock({ n -> Int in n += 1; return n }) == 2 { bothIn.open() }
                    try await withTaskCancellationHandler {
                        await releaseClip1.wait()
                        try Task.checkCancellation()
                    } onCancel: { releaseClip1.open() }
                } else if message.contains("Work on Clip 2") {
                    if entered.withLock({ n -> Int in n += 1; return n }) == 2 { bothIn.open() }
                    try await withTaskCancellationHandler {
                        await releaseClip2.wait()
                        try Task.checkCancellation()
                    } onCancel: { releaseClip2.open() }
                }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseClip1.open(); releaseClip2.open() }
        let chat = editor.agentChat
        let view = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoxClip/AgentChatView.swift"), encoding: .utf8)
        #expect(!view.contains("ForEach(chat.queuedBubbles)"))
        #expect(view.contains("AgentActivityRows"))

        chat.aim = .clip("fq-clip-1")
        let first = Task { await chat.send("First on Clip 1") }
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.workingRows.count >= 1 })
        chat.aim = .clip("fq-clip-2")
        await chat.send("Work on Clip 2")
        await bothIn.wait()
        chat.aim = .clip("fq-clip-1")
        await chat.send("Again on Clip 1")

        let running = chat.activityList.compactMap { item -> String? in
            if case .running(let row) = item.body { return row.scopeLabel }
            return nil
        }
        #expect(running == ["Clip 1", "Clip 2"])
        let waiting = chat.activityList.compactMap { item -> String? in
            if case .waiting(let bubble) = item.body { return bubble.text }
            return nil
        }
        #expect(waiting == ["Again on Clip 1"])
        let ids = chat.activityList.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(chat.activityList.filter { $0.id != "run-on" }.count == chat.workingRows.count + chat.queuedBubbles.count)
        let shown = chat.activityList
        chat.reviewTab = .changes
        #expect(chat.activityList == shown)
        chat.reviewTab = .chat
        #expect(chat.composerStop == .all(2))
        #expect(chat.activityList.contains { if case .running = $0.body { true } else { false } })

        let queued = try #require(chat.queuedBubbles.first)
        #expect(chat.removeQueued(id: queued.id))
        #expect(chat.queuedBubbles.isEmpty)
        #expect(chat.workingRows.map(\.scopeLabel).sorted() == ["Clip 1", "Clip 2"])
        guard case .row(let focused) = chat.activityFocus else {
            Issue.record("Expected focus on a remaining row")
            return
        }
        #expect(chat.workingRows.contains { $0.id == focused })

        releaseClip1.open()
        releaseClip2.open()
        await first.value
        await chat.waitUntilIdle()
    }

    /// #135: one run with waiting work names Stop and hold. A check with no running row still has Stop. The clock does not announce.
    @Test func stopAndHoldNamesTheQueueHoldAndPreflightKeepsStop() async throws {
        let started = ParallelGate()
        let release = ParallelGate()
        let okReply = reply([])
        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                if Self.currentPromptMessage(request.instruction).contains("Run Clip 1") { started.open() }
                try await withTaskCancellationHandler {
                    await release.wait()
                    try Task.checkCancellation()
                } onCancel: { release.open() }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); release.open() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-1")
        let running = Task { await chat.send("Run Clip 1") }
        await started.wait()
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.workingRows.count == 1 })
        chat.draft = "Keep this"
        let focus = chat.focusRevision
        await chat.send("Queued on Clip 1")
        #expect(chat.composerStop == .hold)
        #expect(chat.composerStopLabel == "Stop and hold")
        #expect(chat.composerStopHelp == "Stop this request and hold queued work. Escape.")
        #expect(chat.composerShortcut(escape: true, draftEmpty: true) == .stopAndHold)
        #expect(chat.composerShortcut(escape: true, draftEmpty: false) == .none)
        #if DEBUG
        let before = editor.announcements.count
        _ = chat.workingHeader(at: Date().addingTimeInterval(4), reduceMotion: true)
        _ = chat.workingHeader(at: Date().addingTimeInterval(8), reduceMotion: true)
        #expect(editor.announcements.count == before)
        #endif
        chat.stopFromComposer()
        #if DEBUG
        #expect(editor.announcements.contains("Stopping this request and holding queued work."))
        #endif
        release.open()
        await running.value
        await chat.waitUntilIdle()
        #expect(chat.queuedBubbles.map(\.text) == ["Queued on Clip 1"])
        #expect(chat.queueRunOn?.action.hasPrefix("Run on") == true)
        #expect(chat.draft == "Keep this")
        #expect(chat.focusRevision == focus)
        #expect(await connector.requests.count == 1)

        let probing = ParallelGate()
        let releaseProbe = ParallelGate()
        let checked = ScriptedConnector(script: [{ _, model in
            .init(object: okReply, model: model, stop: .complete)
        }], availability: {
            probing.open()
            await releaseProbe.wait()
            return .ready
        })
        let checking = try openFiveQuestions(checked)
        defer { checking.close(); releaseProbe.open() }
        let preflight = checking.agentChat
        preflight.aim = .clip("fq-clip-1")
        let sending = Task { await preflight.send("Check Clip 1") }
        await probing.wait()
        #expect(preflight.workingRows.isEmpty)
        #expect(preflight.composerStop == .preflight)
        #expect(preflight.composerStopLabel == "Stop")
        preflight.stopFromComposer()
        releaseProbe.open()
        await sending.value
        await preflight.waitUntilIdle()
        #expect(preflight.workingRows.isEmpty)
        #expect(await checked.requests.isEmpty)
    }

    /// #135: promotion keeps the draft and focus. Reopening waits behind Run on, a relink holds ×, and a stale Run on is refused.
    @Test func promotionKeepsTheComposerAndReopenHoldsTheQueue() async throws {
        let firstIn = ParallelGate()
        let secondIn = ParallelGate()
        let releaseFirst = ParallelGate()
        let releaseSecond = ParallelGate()
        let okReply = reply([])
        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                let message = Self.currentPromptMessage(request.instruction)
                if message.contains("Run Clip 1") {
                    firstIn.open()
                    await releaseFirst.wait()
                } else if message.contains("Queued on Clip 1") {
                    secondIn.open()
                    await releaseSecond.wait()
                }
                return .init(object: okReply, model: model, stop: .complete)
            }
        })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseFirst.open(); releaseSecond.open() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-1")
        let running = Task { await chat.send("Run Clip 1") }
        await firstIn.wait()
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.workingRows.count == 1 })
        chat.draft = "Keep this"
        let focus = chat.focusRevision
        await chat.send("Queued on Clip 1")
        releaseFirst.open()
        await secondIn.wait()
        try #require(await TestDeadline.until(timeout: .seconds(90)) { chat.queuedBubbles.isEmpty && chat.workingRows.count == 1 })
        #expect(chat.draft == "Keep this")
        #expect(chat.focusRevision == focus)
        #expect(Set(chat.activityList.map(\.id)).count == chat.activityList.count)
        #expect(chat.activityList.allSatisfy { if case .waiting = $0.body { false } else { true } })
        releaseSecond.open()
        await running.value
        await chat.waitUntilIdle()

        let heldConnector = ScriptedConnector(replies: [])
        let held = try open(heldConnector, savedThread: savedQueue(["Hold this", "And this"]))
        defer { held.close() }
        let queue = held.agentChat
        #expect(queue.queueRunOn?.action.hasPrefix("Run on") == true)
        let waiting = queue.activityList.compactMap { item -> String? in
            if case .waiting(let bubble) = item.body { return bubble.text }
            return nil
        }
        #expect(waiting == ["Hold this", "And this"])
        #expect(await heldConnector.requests.isEmpty)
        let shown = queue.activityList
        queue.reviewTab = .changes
        #expect(queue.activityList == shown)
        held.mediaRelinkCandidate = EditorModel.MediaRelinkCandidate(
            url: URL(fileURLWithPath: "/tmp/voxclip-relink-hold.mov"),
            probe: MediaProbeResult(durationSeconds: 1, isPlayable: true))
        let firstId = try #require(queue.queuedBubbles.first).id
        #expect(queue.removeQueuedReason(id: firstId) == "Finish locating the recording first.")
        #expect(!queue.removeQueued(id: firstId))
        #expect(queue.queuedBubbles.map(\.text) == ["Hold this", "And this"])
        held.cancelMediaRelink()
        queue.resumeQueued(binding: "stale-binding")
        #expect(queue.notice == AgentChatSession.agentChangedReason)
        #expect(queue.needsResumeQueued)
        #expect(await heldConnector.requests.isEmpty)
        #expect(queue.removeQueued(id: firstId))
        #expect(queue.activityFocus == .row(try #require(queue.queuedBubbles.first).id))
    }

    /// Two openings of the open clip as one `propose_timeline` call with versions A and B.
    private func twoOpenings() throws -> JSONValue {
        let probe = try open()
        defer { probe.close() }
        let clip = try #require(probe.project.edits.clips.first)
        let first = try #require(probe.index(clip.startWordId))
        func cut(_ end: Int) -> JSONValue {
            .array([.object(["startWord": .number(Double(first)), "endWord": .number(Double(first + end)), "kind": .string("falseStart"),
                             "reason": .string("Start later.")])])
        }
        return .object([
            "clipId": .string(clip.id), "label": .string("Opening"), "reason": .string("Start on the second word."), "cuts": cut(0),
            "alternates": .array([.object(["clipId": .string(clip.id), "reason": .string("Start on the third word."), "cuts": cut(1)])]),
        ])
    }

    /// A two-version proposal whose turn ended on a question, with its row open on the card.
    private func askedWithTwoOpenings() async throws -> (editor: EditorModel, row: AgentChatViewModel.ReviewRow, connector: ScriptedConnector) {
        let args = try twoOpenings()
        let connector = ScriptedConnector(replies: [
            .object(["say": .string("Two openings are on the card."), "done": .bool(false),
                     "calls": .array([.object(["tool": .string("propose_timeline"), "args": args])]),
                     "question": .object(["text": .string("Add music under the clip?"), "answers": .array([.string("Yes"), .string("No")])])]),
            .object(["say": .string("No music, then."), "calls": .array([]), "done": .bool(true)]),
        ])
        let editor = try open(connector)
        let chat = editor.agentChat
        await chat.send("Give me two ways to open this clip.")
        guard case .question = chat.status else { throw CancellationError() }
        let row = try #require(chat.waitingReviewRows.first { $0.change.hasAlternates })
        chat.openReviewRow(row)
        return (editor, row, connector)
    }

    /// #114 round 6, 8: a question ends its turn and blocks nothing. Every decision on its rows is free, with no reason.
    @Test func aQuestionBlocksNoDecision() async throws {
        let (editor, row, _) = try await askedWithTwoOpenings()
        defer { editor.close() }
        let chat = editor.agentChat
        #expect(!chat.turnCanPublish)
        #expect(chat.keepCardReason(row) == nil)
        #expect(chat.undoReason(row.turnID, change: row.change.id) == nil)
        #expect(chat.reviewEditReason == nil)
        #expect(chat.proposalKeepReason == nil)
        #expect(chat.optionReason == nil)
        #expect(chat.effectUndoReason([]) == "No effects from this turn can be undone.")
        #expect(chat.handleChangeKey("tab", focusInCard: true))
        #expect(chat.activeAlternateID(for: row) == "B")
        chat.keepChangeCard(row)
        #expect(chat.reviewRows.first { $0.change.id == row.change.id }?.state == .kept)
    }

    /// #114 round 8: an answer after a decision on the question turn's rows is a new request built from the project with
    /// that decision. Nothing restarts: no notice, and the question's turn keeps the decision and its transcript.
    @Test func anAnswerAfterADecisionIsANewRequest() async throws {
        let (editor, row, connector) = try await askedWithTwoOpenings()
        defer { editor.close() }
        let chat = editor.agentChat
        let asked = try #require(chat.turns.last)
        chat.keepChangeCard(row)

        await chat.send("No")
        #expect(chat.status == .finished)
        #expect(chat.notice == nil)
        #expect(chat.turns.first { $0.id == asked.id }?.state == .kept)
        #expect(chat.turns.first { $0.id == asked.id }?.summary == asked.summary)
        #expect(chat.turns.last?.id != asked.id)
        #expect(chat.turns.last?.request.text == "No")
        let requests = await connector.requests
        #expect(requests.last?.instruction.contains("You asked: “Add music under the clip?” My answer: No") == true)
    }

    /// #114 round 8 (control): with nothing changed, the answer is a new request too, carrying the question.
    @Test func anAnswerWithNothingChangedIsANewRequest() async throws {
        let (editor, _, connector) = try await askedWithTwoOpenings()
        defer { editor.close() }
        let chat = editor.agentChat
        let asked = try #require(chat.turns.last)

        await chat.send("No")
        #expect(chat.status == .finished)
        #expect(chat.notice == nil)
        #expect(chat.turns.first { $0.id == asked.id } == asked)
        #expect(chat.turns.last?.id != asked.id)
        let requests = await connector.requests
        #expect(requests.last?.instruction.contains("You asked: “Add music under the clip?” My answer: No") == true)
    }

    /// #114: while a Revise runs, its rows wait with main's running-turn reasons; Tab still auditions the other version.
    @Test func aRunningReviseBlocksDecisionsButNotAuditioning() async throws {
        let args = try twoOpenings()
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let versions: JSONValue = .object(["say": .string("Two openings are on the card."), "done": .bool(true),
                                           "calls": .array([.object(["tool": .string("propose_timeline"), "args": args])])])
        let thinking: JSONValue = .object(["say": .string("Looking at the opening."), "done": .bool(true), "calls": .array([])])
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: versions, model: model, stop: .complete) },
            { _, model in
                started.yield(())
                for await _ in released { break }
                return RawCompletion(object: thinking, model: model, stop: .complete)
            },
        ])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Give me two ways to open this clip.")
        let row = try #require(chat.waitingReviewRows.first { $0.change.hasAlternates })
        chat.openReviewRow(row)
        chat.reviseChangeCard(row)
        let revising = Task { await chat.send("Make the opening tighter.") }
        for await _ in entered { break }
        let aimed = try #require(chat.reviewRows.first { $0.change.id == row.change.id })
        #expect(aimed.displayState == .revising)
        #expect(chat.keepCardReason(aimed) == "Stop the running turn to change this proposal.")
        #expect(chat.proposalExportReason == "Stop the running turn to export.")
        #expect(chat.undoReason(aimed.turnID, change: aimed.change.id) == "Stop the running turn to undo a change.")
        #expect(chat.proposalKeepReason == "Stop the running turn to keep these changes.")
        #expect(chat.handleChangeKey("tab", focusInCard: true))
        #expect(chat.activeAlternateID(for: aimed) == "B")
        chat.keepChangeCard(aimed)
        #expect(chat.reviewRows.first { $0.change.id == row.change.id }?.state == .needsYou)
        release.yield(())
        await revising.value
        #expect(!chat.turnCanPublish)
        #expect(chat.keepCardReason(try #require(chat.reviewRows.first { $0.change.id == row.change.id })) == nil)
    }

    /// A row with two versions, opened on its card, whose Revise turn ended on a question.
    private func askingRevise() async throws -> (editor: EditorModel, row: AgentChatViewModel.ReviewRow) {
        let args = try twoOpenings()
        let connector = ScriptedConnector(replies: [
            .object(["say": .string("Two openings are on the card."), "done": .bool(true),
                     "calls": .array([.object(["tool": .string("propose_timeline"), "args": args])])]),
            .object(["say": .string("Before I revise it:"), "done": .bool(false), "calls": .array([]),
                     "question": .object(["text": .string("Keep the false start?"), "answers": .array([.string("Yes"), .string("No")])])]),
        ])
        let editor = try open(connector)
        let chat = editor.agentChat
        await chat.send("Give me two ways to open this clip.")
        let row = try #require(chat.waitingReviewRows.first { $0.change.hasAlternates })
        chat.openReviewRow(row)
        chat.reviseChangeCard(row)
        await chat.send("Make the opening tighter.")
        guard case .question = chat.status else { throw CancellationError() }
        return (editor, try #require(chat.reviewRows.first { $0.change.id == row.change.id }))
    }

    /// #114 round 6, 8: after a Revise asks, the card's K keeps the row like its button; nothing waits for the question.
    @Test func cardKeysActAfterAReviseAsks() async throws {
        let (editor, row) = try await askingRevise()
        defer { editor.close() }
        let chat = editor.agentChat
        #expect(chat.handleChangeKey("tab", focusInCard: true))
        #expect(chat.handleChangeKey("k"))
        #expect(chat.reviewRows.first { $0.change.id == row.change.id }?.state == .kept)
    }

    /// #114 round 6, 8: the proposal bar's Keep works after a Revise asks.
    @Test func theProposalBarKeepsAfterAReviseAsks() async throws {
        let (editor, row) = try await askingRevise()
        defer { editor.close() }
        let chat = editor.agentChat
        #expect(chat.proposalKeepReason == nil)
        chat.keepProposal()
        #expect(chat.turns.first { $0.id == row.turnID }?.isPending == false)
    }

    /// #114 Z11: “Revising…” follows the request going out. While a Revise is checked before it starts, its own row says so;
    /// while a clip-only request is checked, the row the earlier Revise aimed at doesn't.
    @Test func revisingFollowsTheRequestBeingChecked() async throws {
        let args = try twoOpenings()
        let versions: JSONValue = .object(["say": .string("Two openings are on the card."), "done": .bool(true),
                                           "calls": .array([.object(["tool": .string("propose_timeline"), "args": args])])])
        let done: JSONValue = .object(["say": .string("Looked at it."), "done": .bool(true), "calls": .array([])])
        let hold = CheckHold()
        let (checks, entered) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { entered.finish(); release.finish() }
        let connector = ScriptedConnector(script: [versions, done, done].map { reply in { _, model in RawCompletion(object: reply, model: model, stop: .complete) } },
                                          availability: {
            guard await hold.take() else { return .ready }
            entered.yield()
            var wait = releases.makeAsyncIterator()
            _ = await wait.next()
            return .ready
        })
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Give me two ways to open this clip.")
        let row = try #require(chat.waitingReviewRows.first { $0.change.hasAlternates })
        var checking = checks.makeAsyncIterator()

        chat.openReviewRow(row)
        chat.reviseChangeCard(row)
        await hold.arm()
        let revising = Task { await chat.send("Make the opening tighter.") }
        _ = await checking.next()
        #expect(chat.revisingChanges == [row.cursor])
        release.yield()
        await revising.value

        let clip = try #require(editor.project.edits.clips.first?.id)
        await hold.arm()
        let tidying = Task { await chat.send("Tidy the ending.", aim: .clip(clip)) }
        _ = await checking.next()
        #expect(chat.isRunning)
        #expect(chat.revisingChanges.isEmpty)
        release.yield()
        await tidying.value
    }

    /// Holds the next status check once it is armed.
    /// r17 (P12): two steers with the same words, stopped together, are two quote entries with their own keys; Dismiss on one
    /// and Edit on the other each act on their own entry.
    @Test(.timeLimit(.minutes(5))) func twoIdenticalSteersStoppedTogetherAreTwoEntries() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released)])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Keep the joke.", steer: true)
        await chat.send("Keep the joke.", steer: true)
        chat.stop()
        release.yield(())
        release.finish()
        await running.value
        await chat.waitUntilIdle()
        try #require(chat.quote.map(\.request.text) == ["Keep the joke.", "Keep the joke."])
        let keys = chat.quote.map(\.key)
        try #require(Set(keys).count == 2)
        #expect(chat.dismissQuoted(key: keys[0]))
        #expect(chat.quote.map(\.key) == [keys[1]])
        #expect(chat.editQuoted(key: keys[1]))
        #expect(chat.quote.isEmpty)
        #expect(chat.draft == "Keep the joke.")
        #expect(await connector.requests.count == 1)
    }

    /// The opening question as it is said: it names its clip, as the card's header does (r17 R11).
    nonisolated private static func asksOpenOnTheResult(_ line: String) -> Bool {
        line.contains(" asks about Clip ") && line.hasSuffix(": Open on the result?")
    }

    /// r17 (R11, LOSTMAIN3): after Stop with a steer waiting, the stop line is said first and then the quote, as on main, so
    /// the stop line never cuts the quote off.
    #if DEBUG
    @Test(.timeLimit(.minutes(5))) func stopWithAWaitingSteerSaysTheStopLineThenTheQuote() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released)])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Keep the joke.", steer: true)
        editor.announcements = []
        chat.stop()
        release.yield(())
        release.finish()
        await running.value
        await chat.waitUntilIdle()
        let said = editor.announcements
        #expect(said.count >= 2)
        #expect(said.dropLast().last?.hasSuffix(" stopped.") == true)
        #expect(said.last?.contains("Keep the joke.") == true)
    }

    /// r18 V5 (r17 S3): one project-changing notification brings back a failed queued message and lets the question it held
    /// answer. The nested project sync refreshes the card without saying it: the quote is said first, the question last.
    @Test(.timeLimit(.minutes(5))) func aFailedMessageThatFreesAQuestionIsQuotedBeforeTheQuestionIsSaid() async throws {
        let clip1In = ParallelGate(), clip2In = ParallelGate()
        let releaseClip1 = ParallelGate(), releaseClip2 = ParallelGate()
        let signedOut = Mutex(false)
        let clip1 = "fq-clip-1", clip2 = "fq-clip-2"
        let question = Self.openingQuestion, done = Self.doneReply
        let connector = ScriptedConnector(script: (0..<3).map { _ in
            { request, model in
                let message = Self.currentPromptMessage(request.instruction)
                if message.contains("Tighten the opening.") {
                    clip1In.open()
                    await releaseClip1.wait()
                    // The creator signs out before the follow-up queued behind this request is checked.
                    signedOut.withLock { $0 = true }
                    return .init(object: question, model: model, stop: .complete)
                }
                if message.contains("Work on Clip 2") {
                    clip2In.open()
                    await releaseClip2.wait()
                }
                return .init(object: done, model: model, stop: .complete)
            }
        }, availability: { signedOut.withLock { $0 } ? .unavailable(reason: "Sign in to Claude Code again.") : .ready })
        let editor = try openFiveQuestions(connector)
        defer { editor.close(); releaseClip1.open(); releaseClip2.open() }
        let chat = editor.agentChat
        chat.aim = .clip(clip2)
        let working = Task { await chat.send("Work on Clip 2") }
        await clip2In.wait()
        chat.aim = .clip(clip1)
        let asking = Task { await chat.send("Tighten the opening.") }
        await clip1In.wait()
        await chat.send("Tidy the ending.")
        #expect(chat.queuedBubbles.map(\.text) == ["Tidy the ending."])
        editor.announcements = []
        releaseClip1.open()
        try #require(await TestDeadline.until { chat.quote.contains { $0.request.text == "Tidy the ending." } })
        try #require(await TestDeadline.until { editor.announcements.contains { Self.asksOpenOnTheResult($0) } })
        let said = editor.announcements
        let quoted = try #require(said.firstIndex { $0.contains("Tidy the ending.") })
        let asked = try #require(said.firstIndex { Self.asksOpenOnTheResult($0) })
        #expect(quoted < asked, "Said: \(said)")
        #expect(said.filter { Self.asksOpenOnTheResult($0) }.count == 1)
        releaseClip2.open()
        await asking.value
        await working.value
        await chat.waitUntilIdle()
    }
    #endif

    /// r18 (WINFIXES3's twin), r17 R1 in the chat: a steer stopped before it went out comes back in the quote. Dismissed, it is
    /// gone from the quote, and its text still never goes out in the next request.
    @Test(.timeLimit(.minutes(5))) func aDismissedStoppedSteerNeverGoesOutWithTheNextMessage() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Keep the joke.", steer: true)
        chat.stop()
        release.yield(())
        release.finish()
        await running.value
        await chat.waitUntilIdle()
        #expect(chat.quote.map(\.request.text) == ["Keep the joke."])
        #expect(chat.dismissQuoted(key: try #require(chat.quote.first).key))
        #expect(chat.quote.isEmpty)
        await chat.send("Tidy the ending.")
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("Tidy the ending.") == true)
        #expect(requests.last?.instruction.contains("Keep the joke.") == false)
    }

    nonisolated private static let openingQuestion: JSONValue = .object([
        "say": .string("Before I start:"), "done": .bool(false), "calls": .array([]),
        "question": .object(["text": .string("Open on the result?"), "answers": .array([.string("Yes"), .string("No")])])])
    nonisolated private static let doneReply: JSONValue = .object(["say": .string("Opened on the result."), "done": .bool(true), "calls": .array([])])

    /// A reply that signals `entered`, then waits for one `release`.
    private func held(_ reply: JSONValue, entered: AsyncStream<Void>.Continuation, released: AsyncStream<Void>) -> ScriptedConnector.Reply {
        { _, model in
            entered.yield()
            var wait = released.makeAsyncIterator()
            _ = await wait.next()
            return RawCompletion(object: reply, model: model, stop: .complete)
        }
    }

    /// #114 round 8: Undo and Redo after a question leave it as it ended. Nothing closes or stops it, and once Redo brings
    /// its turn back as the latest, the card answers it again.
    @Test func undoAndRedoLeaveTheQuestionAsItEnded() async throws {
        let connector = ScriptedConnector(replies: [Self.openingQuestion, Self.doneReply])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(chat.turns.last)

        undo.undo()
        #expect(!editor.project.edits.cutWordIds.contains(word))
        #expect(chat.status != .stopped)
        #if DEBUG
        #expect(editor.announcements.contains { $0.hasSuffix("stopped.") } == false)
        #endif
        undo.redo()
        #expect(editor.project.agentThread?.turns.last == asked)
        #expect(chat.questionReason(for: asked) == nil)
        await chat.answer("Yes")
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked: “Open on the result?” My answer: Yes") == true)
    }

    /// #114 round 7 (control): a snapshot taken while a turn ran, restored after it finished, never brings the turn back
    /// running: no session runs it any more.
    @Test func undoToASnapshotTakenWhileATurnRanStopsIt() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let editor = try open(ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released)]))
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        let turn = try #require(editor.project.agentThread?.turns.last)
        #expect(turn.state == .running)
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        release.yield()
        release.finish()
        await running.value

        undo.undo()
        #expect(!editor.project.edits.cutWordIds.contains(word))
        #expect(editor.project.agentThread?.turns.first { $0.id == turn.id }.map { $0.state != .running } ?? true)
    }

    /// r16 (decision 6): Undo restores only what a run owns right now. A snapshot taken while a turn ran, restored once that
    /// turn stopped at its step budget and can be continued, brings the row back stopped, never running.
    @Test func undoToASnapshotTakenWhileATurnRanLeavesItsContinuableTurnStopped() async throws {
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let next: ScriptedConnector.Reply = { _, model in RawCompletion(object: working, model: model, stop: .complete) }
        // The turn's first step waits; the rest of its eight steps work on, so it stops at its step budget.
        let editor = try open(ScriptedConnector(script: [held(working, entered: started, released: released)] + Array(repeating: next, count: 7)))
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        let turn = try #require(editor.project.agentThread?.turns.last)
        #expect(turn.state == .running)
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        release.yield()
        release.finish()
        await running.value
        await chat.waitUntilIdle()
        guard case .budget = chat.status else { Issue.record("Expected the step budget, got \(chat.status)"); return }

        undo.undo()
        #expect(!editor.project.edits.cutWordIds.contains(word))
        #expect(editor.project.agentThread?.turns.first { $0.id == turn.id }?.state == .stopped)
    }

    /// r16 (decision 6): a restored snapshot never brings back a queued row the session doesn't own. A request queued when
    /// the snapshot was taken, which has run since, isn't queued again after Cmd-Z, and reopening and pressing Run on sends
    /// nothing twice.
    @Test func undoNeverRequeuesARequestThatRan() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Make it shorter.")
        #expect(editor.project.agentThread?.turns.contains { $0.state == .queued && $0.request.text == "Make it shorter." } == true)
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        release.yield()
        release.finish()
        await running.value
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 2)

        undo.undo()
        #expect(!editor.project.edits.cutWordIds.contains(word))
        #expect(editor.project.agentThread?.turns.contains { $0.state == .queued } == false)
        #expect(chat.queuedBubbles.isEmpty && chat.queueRunOn == nil)
        chat.resumeQueued()
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 2)

        // Reopened from what it saved, the chat holds nothing to run on.
        let reopened = try open(ScriptedConnector(replies: []), savedThread: editor.project.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.isEmpty && reopened.agentChat.queueRunOn == nil)
    }

    /// r17 (R4, P5): Undo restores a snapshot with 200 saved turns while the chat holds a queued row, so the restore would
    /// hold 201. It goes through the save's retention pass: the oldest history turn gives way, the queued row stays once,
    /// and the document still encodes for a save.
    @Test(.timeLimit(.minutes(5))) func undoAtTheTurnLimitKeepsTheQueuedRowAndTheDocumentSaves() async throws {
        func history(_ count: Int) -> [AgentTurn] {
            (0..<count).map {
                var turn = AgentTurn(id: "h\($0)", createdAt: Date(timeIntervalSince1970: Double($0)), request: .init(text: "Tighten clip \($0)"),
                                     connector: "claude-code", model: "fixture", summary: "Done.", state: .stopped)
                turn.completedAt = turn.createdAt
                return turn
            }
        }
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector, savedThread: .init(id: "full", turns: history(AgentThreadWire.maxTurns)))
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = ProjectUndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Make it shorter.")
        #expect(editor.project.agentThread?.turns.count == AgentThreadWire.maxTurns)
        // While the turn runs, editor Undo waits (#138).
        #expect(editor.undoReason == "Stop the running turn to undo.")
        undo.undo()
        #expect(editor.project.edits.cutWordIds.contains(word))
        // Stop the running turn so the queued row stays held behind Run on at the turn limit, then Undo fits via retention.
        chat.stop()
        release.yield(())
        release.finish()
        await running.value
        await chat.waitUntilIdle()
        #expect(editor.undoReason == nil)
        undo.undo()
        #expect(!editor.project.edits.cutWordIds.contains(word))
        let turns = editor.project.agentThread?.turns ?? []
        #expect(turns.count <= AgentThreadWire.maxTurns)
        #expect(turns.filter { $0.state == .queued && $0.request.text == "Make it shorter." }.count == 1)
        #expect(editor.chatHistoryNotice == nil)
        #expect(throws: Never.self) { _ = try JSONProjectStore.encodeForSave(editor.project) }
    }

    /// r18 (T4's twin): a chat-decision Undo restores the snapshot's own rows: a stale running row no run owns and two queued
    /// rows, beside live ones. The running row ends stopped, and of the queued rows only the one still waiting comes back,
    /// which is all that saves.
    @Test func aChatDecisionUndoStopsAStaleRunningRowAndKeepsOnlyTheWaitingQueuedRow() throws {
        func row(_ id: String, _ text: String, _ state: AgentTurn.State) -> AgentTurn {
            AgentTurn(id: id, createdAt: Date(timeIntervalSince1970: 1_795_790_000), request: .init(text: text),
                      connector: "claude-code", model: "fixture", state: state)
        }
        let turns = [row("p", "Polish the opening.", .pending), row("r", "Tighten the ending.", .running),
                     row("q1", "Make it shorter.", .queued), row("q2", "Add captions.", .queued)]
        let editor = try open(ScriptedConnector(replies: [Self.doneReply]), savedThread: .init(id: "snapshot", turns: turns))
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        undo.beginUndoGrouping()
        chat.keep("p")
        undo.endUndoGrouping()
        #expect(editor.project.agentThread?.turns.first { $0.id == "r" }?.state == .running)
        if let captions = chat.queuedBubbles.first(where: { $0.text == "Add captions." }) { #expect(chat.removeQueued(id: captions.id)) }
        undo.undo()
        let thread = try #require(editor.project.agentThread)
        #expect(thread.turns.first { $0.id == "p" }?.isPending == true)
        #expect(thread.turns.first { $0.id == "r" }?.state == .stopped)
        let saved = try ProjectJSON.decode(JSONProjectStore.encodeForSave(editor.project)).agentThread
        #expect(saved?.turns.contains { $0.state == .running } == false)
        #expect(thread.turns.filter { $0.state == .queued }.map(\.id) == ["q1"])
        #expect(saved?.turns.filter { $0.state == .queued }.map(\.id) == ["q1"])
        #expect(chat.queuedBubbles.map(\.text) == ["Make it shorter."])
    }

    /// r18 (S7): when Undo can't fit the chat from then, the passing line says so, and a later decision clears it like any
    /// other line. 198 rows hold purchases and never give way. The Keep frees one pending row, whose place the saved row of
    /// a request held for key approval takes; Undo brings the kept row back pending beside that held row, so it can't fit.
    /// r19 (W5): the line is spoken, and with the chat hidden the stage shows it, until the same decision clears it.
    @Test(.timeLimit(.minutes(5)), arguments: [true, false]) func aRestoreThatCantFitSaysSoUntilTheNextDecision(chatShown: Bool) async throws {
        var turns = (0..<(AgentThreadWire.maxTurns - 2)).map { index -> AgentTurn in
            var turn = AgentTurn(id: "b\(index)", createdAt: Date(timeIntervalSince1970: Double(index)), request: .init(text: "Add music \(index)"),
                                 connector: "claude-code", model: "fixture", summary: "Added.", state: .stopped)
            turn.completedAt = turn.createdAt
            turn.events = [.init(kind: .bought, undoName: "Add music", target: "Clip 1", at: turn.createdAt)]
            return turn
        }
        for id in ["p1", "p2"] {
            var turn = AgentTurn(id: id, createdAt: Date(timeIntervalSince1970: 1_000), request: .init(text: "Tighten \(id)."),
                                 connector: "claude-code", model: "fixture", summary: "Tightened.", state: .pending)
            turn.completedAt = turn.createdAt
            turns.append(turn)
        }
        let connector = ScriptedConnector(replies: [Self.doneReply])
        await connector.setSignIn("api_key")
        let editor = try open(connector, savedThread: .init(id: "full", turns: turns))
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        undo.beginUndoGrouping()
        chat.keep("p1")
        undo.endUndoGrouping()
        await chat.send("Tighten the opening.")
        guard case .approvalRequired = chat.status else { Issue.record("Expected the approval, got \(chat.status)"); return }
        #expect(editor.project.agentThread?.turns.contains { $0.id == "p1" } == false)
        #expect(editor.project.agentThread?.turns.contains { $0.state == .queued } == true)
        let shell = WorkspaceShell(app: editor.app)
        shell.layout.chatVisible = chatShown
        undo.undo()
        #expect(editor.project.agentThread?.turns.contains { $0.id == "p1" } == false)
        #expect(chat.notice == EditorModel.restoreRoomNotice)
        #expect(editor.chatHistoryNotice == nil)
        #if DEBUG
        #expect(editor.announcements.filter { $0 == EditorModel.restoreRoomNotice }.count == 1)
        #endif
        #expect(shell.stageChatNotice(for: editor) == (chatShown ? nil : EditorModel.restoreRoomNotice))
        undo.beginUndoGrouping()
        chat.keep("p2")
        undo.endUndoGrouping()
        #expect(editor.project.agentThread?.turns.first { $0.id == "p2" }?.state == .kept)
        #expect(chat.notice == nil)
        #expect(shell.stageChatNotice(for: editor) == nil)
    }

    /// r22 B7 (CC3): a Run on that releases the hold clears the restore warning, in the chat and on the stage with the chat
    /// hidden. A message waits behind Run on (Not Now) and the agent switches to a plan; a refused restore posts the warning
    /// as the editor does, then Run on sends the message. The full-thread refusal itself is covered above; this one stays small.
    @Test(.timeLimit(.minutes(5)), arguments: [true, false]) func aRunOnThatGoesAheadClearsTheRestoreWarning(chatShown: Bool) async throws {
        let connector = ScriptedConnector(replies: [Self.doneReply])
        await connector.setSignIn("api_key")
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected the approval, got \(chat.status)"); return }
        await chat.respond(approval, allow: false)
        #expect(chat.queuedBubbles.map(\.text) == ["Tighten the opening."])
        await connector.setSignIn("plan")
        let shell = WorkspaceShell(app: editor.app)
        shell.layout.chatVisible = chatShown
        chat.restoreDidNotFit(EditorModel.restoreRoomNotice)
        #expect(chat.notice == EditorModel.restoreRoomNotice)
        #expect(shell.stageChatNotice(for: editor) == (chatShown ? nil : EditorModel.restoreRoomNotice))
        chat.resumeQueued(binding: chat.queueRunOn?.binding)
        // Run on only launches the request, so wait for it to go out and for its turn to settle before the editor closes.
        try #require(await TestDeadline.until(timeout: .seconds(90)) { await connector.requests.count == 1 })
        try #require(await TestDeadline.until(timeout: .seconds(90)) {
            editor.project.agentThread?.turns.contains { $0.state == .running || $0.state == .queued } == false
        })
        await chat.waitUntilIdle()
        #expect(chat.notice == nil)
        #expect(shell.stageChatNotice(for: editor) == nil)
    }

    /// r17 (R3): Cmd-Z while a queued request is in its check keeps that request's saved row. Stop then holds it behind Run on
    /// with its row in the project, so after a reopen it is there once and Run on sends it once.
    @Test(.timeLimit(.minutes(5))) func undoDuringAQueuedRequestsCheckKeepsItsSavedRowThroughStopAndReopen() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let checks = Count()
        let checking = ParallelGate(), finishCheck = ParallelGate()
        let connector = ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }],
                                          availability: {
            // The second check is the queued request's own, once it is promoted.
            if checks.next() == 2 { checking.open(); await finishCheck.wait() }
            return .ready
        })
        let editor = try open(connector)
        defer { editor.close(); finishCheck.open() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Make it shorter.")
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        release.yield()
        release.finish()
        // The send returns only once the queue drains, so wait for the promoted request's check instead.
        await checking.wait()
        undo.undo()
        chat.stop()
        finishCheck.open()
        await running.value
        await chat.waitUntilIdle()
        let rows = editor.project.agentThread?.turns.filter { $0.state == .queued && $0.request.text == "Make it shorter." } ?? []
        #expect(rows.count == 1)
        #expect(chat.queuedBubbles.map(\.text) == ["Make it shorter."] && chat.queueRunOn != nil)
        #expect(await connector.requests.count == 1)

        // Reopened from what it saved, the held row is there once and Run on sends it once.
        let next = ScriptedConnector(replies: [Self.doneReply])
        let reopened = try open(next, savedThread: editor.project.agentThread)
        defer { reopened.close() }
        #expect(reopened.agentChat.queuedBubbles.map(\.text) == ["Make it shorter."])
        reopened.agentChat.resumeQueued(binding: reopened.agentChat.queueRunOn?.binding)
        await reopened.agentChat.waitUntilIdle()
        let sent = await next.requests
        #expect(sent.count == 1)
        #expect(sent.first?.instruction.contains("Make it shorter.") == true)
    }

    /// #114 round 7: steers live only in the session. While one waits behind a running request, what the autosave writes
    /// holds none of it.
    @Test func autosaveNeverHoldsAQueuedSteer() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let editor = try open(ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released),
                                                         { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }]))
        defer { editor.close() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        let steer = "Keep the false start out of it."
        chat.draft = steer
        await chat.submitDraft(steer: true)
        let saved = try JSONProjectStore.encodeForSave(editor.project)
        #expect(String(decoding: saved, as: UTF8.self).contains(steer) == false)
        release.yield()
        release.finish()
        await running.value
    }

    #if DEBUG
    /// r23 C3 (WARNINGSCARDS1): the card's reason comes from observed chat state. While the card's own answer runs, it reads
    /// "Claude is working on this clip.". Read inside observation tracking, as the card's body reads it, that observation
    /// fires when the answer finishes, is stopped after it went out, or is refused at the gate by a Stop before it went out,
    /// and the reason changes.
    @Test(arguments: ["finish", "stop", "gate"]) func theCardsReasonRedrawsWhenItsAnswerEnds(_ ending: String) async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(Self.doneReply, entered: started, released: released)])
        let editor = try open(connector)
        let preparing = ParallelGate()
        defer { editor.close(); release.finish(); preparing.open() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        let (prepared, preparingStarted) = AsyncStream<Void>.makeStream()
        if ending == "gate" {
            try #require(chat.sessionForTesting).preparingRequest = {
                preparingStarted.yield(())
                await preparing.wait()
            }
        }
        let answering = Task { await chat.answer("Yes") }
        if ending == "gate" { for await _ in prepared { break } } else { for await _ in entered { break } }
        let redrawn = Mutex(false)
        let reason = withObservationTracking { chat.questionReason(for: card) } onChange: { redrawn.withLock { $0 = true } }
        #expect(reason == "Claude is working on this clip.")
        switch ending {
        case "finish": release.yield(())
        case "stop": chat.stop()
        default:
            chat.stop()
            preparing.open()
        }
        await answering.value
        try #require(await TestDeadline.until(timeout: .seconds(10)) { redrawn.withLock { $0 } })
        #expect(chat.questionReason(for: card) != "Claude is working on this clip.")
        if ending != "finish" { #expect(await connector.requests.count == (ending == "stop" ? 2 : 1)) }
    }
    #endif

    /// #114 R2, round 8: the question card answers only while its turn is the latest and nothing runs. While the answer is
    /// out, and after it, the card stays under its turn with its buttons disabled and a reason, so a second answer can't go
    /// out.
    @Test func theQuestionCardIsDisabledAfterALaterRequest() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(Self.doneReply, entered: started, released: released)])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        #expect(chat.questionReason(for: asked) == nil)
        let first = Task { await chat.answer("Yes") }
        for await _ in entered { break }
        // While its own answer is out, the card says where that answer works (r22 B5); after it, the closed reason.
        #expect(chat.questionReason(for: asked) == "Claude is working on this clip.")
        await chat.answer("No")
        release.yield()
        release.finish()
        await first.value
        #expect(await connector.requests.count == 2)
        #expect(chat.question(for: asked) != nil)
        #expect(chat.reviewQuestion == nil)
        #expect(chat.questionReason(for: asked) == "A later request came after this question.")
        await chat.answer("No")
        #expect(await connector.requests.count == 2)
        #expect(chat.status == .finished)
    }

    /// #114 V3: a question belongs to its turn instance. A snapshot from before it is restored, as Undo or Revert does, then
    /// an unrelated request becomes the new first turn and finishes: no card, no inbox entry, and nothing goes out with
    /// the question.
    @Test func anUndoneQuestionLeavesNoCardOnALaterTurnWithItsID() async throws {
        let connector = ScriptedConnector(replies: [Self.openingQuestion, Self.doneReply])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let before = editor.project
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(chat.turns.last)
        // A real request comes at least a millisecond later; the turn instance is its ID and creation time.
        try await Task.sleep(for: .milliseconds(3))
        _ = editor.replace(before, name: "Undo", restoringSnapshot: true)
        #expect(chat.turns.contains { $0.id == asked.id } == false)
        #expect(chat.reviewQuestion == nil)

        await chat.send("Add a warm music bed.")
        // r16: #112's session never hands a turn ID out twice, so the next turn can't take the asking turn's ID; either way
        // no card attaches to it.
        let next = try #require(chat.turns.last)
        #expect(next.id != asked.id || next.createdAt != asked.createdAt)
        #expect(await connector.requests.last?.instruction.contains("You asked:") == false)
        #expect(chat.question(for: next) == nil)
        #expect(chat.reviewQuestion == nil)
        #expect(chat.needsYouCount == chat.waitingReviewRows.count)
    }

    /// #114 V4: a card answer is an ordinary send of the option with the composer's aim and attachments; the draft stays.
    /// Through the key approval, the request that goes out carries all of it and the question.
    @Test func aCardAnswerCarriesTheAimAndAttachmentsThroughTheKeyApproval() async throws {
        let connector = ScriptedConnector(replies: [Self.openingQuestion, Self.doneReply])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        await connector.setSignIn("api_key")
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let mark = try #require(AgentAim.mark(editor.renderedActiveClipID, seconds: 1, shape: shape, project: editor.project))
        let clip = try #require(editor.project.edits.clips.first { $0.id == editor.renderedActiveClipID })
        let other = try #require(editor.project.edits.clips.first { $0.id != clip.id })
        let words = AgentTurn.Context(kind: .words, clipId: clip.id, startWordId: clip.startWordId, endWordId: clip.startWordId)
        let second = AgentTurn.Context(kind: .clip, clipId: other.id)
        chat.aim = mark
        chat.attachSelection([words], adding: false)
        chat.attach(second)
        chat.draft = "A note I'm still writing"
        await chat.answer("Yes")
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected the approval, got \(chat.status)"); return }
        #expect(chat.draft == "A note I'm still writing")
        #expect(chat.attachments.isEmpty)
        #expect(await connector.requests.count == 1)

        await chat.respond(approval, allow: true)
        let requests = await connector.requests
        #expect(requests.count == 2)
        let instruction = requests.last?.instruction ?? ""
        #expect(instruction.contains("You asked: “Open on the result?” My answer: Yes"))
        #expect(instruction.contains("\"kind\":\"mark\""))
        #expect(instruction.contains("\"kind\":\"words\""))
        #expect(instruction.contains(other.id))
        let sent = chat.turns.last?.request
        #expect(sent?.text == "Yes")
        #expect(sent?.context == [words, second])
        #expect(sent?.aim == mark.resolvingMark(in: editor.project))
    }

    /// #114 V7: while an answer waits for the key approval, the question can't be answered again: the inbox neither shows
    /// nor counts it, and its card says why. r17 (R7, P8): the inbox renders the list it counts.
    @Test func anAnswerWaitingForApprovalTakesTheQuestionOutOfTheInbox() async throws {
        let inbox = try String(contentsOfFile: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VoxClip/AgentReviewInbox.swift").path, encoding: .utf8)
        #expect(inbox.contains("ForEach(chat.inboxQuestions)"))
        #expect(!inbox.contains("ForEach(chat.openQuestions)"))
        #expect(inbox.contains("waitingReviewRows.count + inboxQuestions.count"))
        let connector = ScriptedConnector(replies: [Self.openingQuestion, Self.doneReply])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(chat.turns.last)
        #expect(chat.needsYouCount == chat.waitingReviewRows.count + 1)
        #expect(chat.inboxQuestions.map(\.turn) == [.init(asked)])
        await connector.setSignIn("api_key")
        await chat.answer("Yes")
        guard case .approvalRequired = chat.status else { Issue.record("Expected the approval, got \(chat.status)"); return }
        #expect(chat.reviewQuestion == nil)
        #expect(chat.inboxQuestions.isEmpty)
        #expect(chat.needsYouCount == chat.waitingReviewRows.count)
        // The transcript keeps the card, disabled with its reason.
        #expect(chat.questionCard(for: asked) != nil)
        #expect(chat.questionReason(for: asked) != nil)
        await chat.answer("No")
        #expect(await connector.requests.count == 1)
    }

    #if DEBUG
    /// #114 V8: a question is announced once when it is asked, not again when another connector's session takes it over.
    @Test func aQuestionIsAnnouncedOnce() async throws {
        let editor = try open(ScriptedConnector(replies: [Self.openingQuestion]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asks: (String) -> Bool = { Self.asksOpenOnTheResult($0) }
        #expect(editor.announcements.filter(asks).count == 1)
        let original = chat.provider?.id
        let others = chat.providers.filter { $0.id != original && AgentChatViewModel.supports($0) }
        let replacement = try #require(others.first { chat.providerReason($0) == nil })
        editor.app.connectorOverride = { _ in ScriptedConnector(replies: [Self.doneReply]) }
        chat.selectProvider(replacement)
        chat.syncProject()
        #expect(chat.reviewQuestion != nil)
        #expect(editor.announcements.filter(asks).count == 1)
    }
    #endif

    /// #114 XM3: setting up or switching the AI never detaches a running turn's session. Both wait with the running-turn
    /// reason, Stop still stops the turn, and its end reaches the editor.
    @Test func settingUpTheAIDuringARunKeepsItsSession() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let editor = try open(ScriptedConnector(script: [held(Self.doneReply, entered: started, released: released)]))
        defer { editor.close() }
        let chat = editor.agentChat
        let selected = chat.provider?.id
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        let turn = try #require(editor.project.agentThread?.turns.last)
        #expect(chat.agentChangeReason == AgentChatViewModel.agentRunningReason)
        chat.switchToClaudeCode()
        chat.setUp(.claudeCode)
        #expect(chat.provider?.id == selected)
        chat.stop()
        release.yield()
        release.finish()
        await running.value
        #expect(chat.status == .stopped)
        #expect(editor.project.agentThread?.turns.first { $0.id == turn.id }?.state == .stopped)
    }

    /// #114 V6: every question keeps its card under its turn. After a second question, the first card stays, disabled with
    /// its reason, and only the latest one answers.
    @Test func everyQuestionKeepsItsCard() async throws {
        let again: JSONValue = .object([
            "say": .string("Opened on the result."), "done": .bool(false), "calls": .array([]),
            "question": .object(["text": .string("Louder?"), "answers": .array([.string("Yes"), .string("No")])])])
        let editor = try open(ScriptedConnector(replies: [Self.openingQuestion, again]))
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        let first = try #require(chat.turns.last)
        await chat.answer("Yes")
        let second = try #require(chat.turns.last)
        #expect(second.id != first.id)
        #expect(chat.question(for: first)?.text == "Open on the result?")
        #expect(chat.questionReason(for: first) == "A later request came after this question.")
        #expect(chat.question(for: second)?.text == "Louder?")
        #expect(chat.questionReason(for: second) == nil)
        #expect(chat.reviewQuestion?.text == "Louder?")
    }

    /// #114 W5, the review's case: a turn asks while a hand cut is made, and its answer asks again. Undoing the cut restores
    /// the turn as it was before it asked, stopped: no card, no inbox entry, and the next send carries no question.
    @Test func undoToASnapshotFromBeforeAQuestionShowsNoCard() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let again: JSONValue = .object([
            "say": .string("Opened on the result."), "done": .bool(false), "calls": .array([]),
            "question": .object(["text": .string("Louder?"), "answers": .array([.string("Yes"), .string("No")])])])
        let connector = ScriptedConnector(script: [held(Self.openingQuestion, entered: started, released: released),
                                                   { _, model in RawCompletion(object: again, model: model, stop: .complete) },
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        let turn = try #require(editor.project.agentThread?.turns.last)
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        release.yield()
        release.finish()
        await running.value
        guard case .question = chat.status else { Issue.record("Expected a question, got \(chat.status)"); return }
        await chat.answer("Yes")
        #expect(chat.reviewQuestion?.text == "Louder?")

        undo.undo()
        let restored = try #require(editor.project.agentThread?.turns.last)
        #expect(restored.id == turn.id)
        #expect(restored.state == .stopped)
        #expect(chat.question(for: restored) == nil)
        #expect(chat.reviewQuestion == nil)
        #expect(chat.needsYouCount == chat.waitingReviewRows.count)
        await chat.send("Add a warm music bed.")
        #expect(await connector.requests.count == 3)
        #expect(await connector.requests.last?.instruction.contains("You asked:") == false)
    }

    /// r17 (R5, MACPATHS1): Cmd-Z while a card's answer runs restores a snapshot without the answer's row, so the question
    /// reads open again; the card stays blocked while Claude works on its clip, and the question is never answered twice.
    @Test(.timeLimit(.minutes(5))) func undoWhileAnAnswerRunsKeepsItsCardBlocked() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(Self.doneReply, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        // An undoable edit whose snapshot already holds the question.
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        let answering = Task { await chat.answer("Yes", to: card.turn) }
        for await _ in entered { break }
        // While the answer runs, editor Undo waits (#138) so the answer's row stays and the card stays blocked.
        #expect(editor.undoReason == "Stop the running turn to undo.")
        undo.undo()
        #expect(editor.project.edits.cutWordIds.contains(word))
        let reason = card.scope.clipID == nil ? "Claude is working on the full take." : "Claude is working on this clip."
        #expect(chat.questionReason(for: card) == reason)
        #expect(chat.answerableQuestions.isEmpty)
        #expect(!(await chat.answer("No", to: card.turn)))
        release.yield(())
        release.finish()
        _ = await answering.value
        await chat.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.contains { $0.instruction.contains("My answer: No") } == false)
    }

    /// r18 (RULEHOLES5): a card blocked by a running request names that request's scope. Clip 1's question, reopened by Cmd-Z
    /// while the full take runs, says Claude is working on the full take, not on this clip.
    @Test(.timeLimit(.minutes(5))) func aBlockedCardNamesTheScopeOfTheRequestRunning() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(Self.doneReply, entered: started, released: released)])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        chat.aim = .clip("fq-clip-1")
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        #expect(card.scope == .clip("fq-clip-1"))
        // An undoable edit whose snapshot already holds the question.
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        chat.aim = nil
        let finding = Task { await chat.send("Find clips across the take.") }
        for await _ in entered { break }
        #expect(chat.workingRows.map(\.scopeLabel) == ["All"])
        #expect(editor.undoReason == "Stop the running turn to undo.")
        undo.undo()
        #expect(editor.project.edits.cutWordIds.contains(word))
        #expect(chat.questionReason(for: card) == "Claude is working on the full take.")
        release.yield(())
        release.finish()
        await finding.value
        await chat.waitUntilIdle()
    }

    #if DEBUG
    /// r19 (W2): an answer that fails before it goes out offers no Try Again or Continue on the Mac, so its card answers again
    /// at once (r18 V4), nothing keeps the failed answer to send later, and the next answer goes out once with its question.
    @Test(.timeLimit(.minutes(5))) func anAnswerThatFailedBeforeItWentOutLeavesItsCardAnswerable() async throws {
        struct HostDidNotStart: Error {}
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) },
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-2")
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        let session = try #require(chat.sessionForTesting)
        session.preparingRequest = { throw HostDidNotStart() }
        #expect(await chat.answer("Yes", to: card.turn))
        await chat.waitUntilIdle()
        session.preparingRequest = nil
        #expect(await connector.requests.count == 1)
        #expect(editor.project.agentThread?.turns.last?.state == .failed)
        #expect(session.liveTurnIDs(in: .resumable).isEmpty)
        #expect(chat.openQuestions.contains { $0.turn == card.turn })
        #expect(chat.questionReason(for: card) == nil)
        #expect(await chat.answer("No", to: card.turn))
        await chat.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked: “Open on the result?” My answer: No") == true)
        #expect(!chat.openQuestions.contains { $0.turn == card.turn })
    }
    #endif

    #if DEBUG
    /// r19 (W1 U2): a pending marked steer never moves its row. Clip 2 has a question open; a send on Clip 1 is steered with
    /// a picture mark on Clip 2. A hand edit during the picture capture, then Stop before the steer goes out, and Undo of the
    /// edit: the steer is quoted, the stopped row keeps Clip 1, and Clip 2's card stays answerable.
    @Test(.timeLimit(.minutes(5))) func aMarkedSteerStoppedDuringItsCaptureNeverMovesTheRowThroughUndo() async throws {
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(working, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        await connector.setImageSupport(true)
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        chat.aim = .clip("fq-clip-2")
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        #expect(card.scope == .clip("fq-clip-2"))
        let session = try #require(chat.sessionForTesting)
        let (capturing, capture) = AsyncStream<Void>.makeStream()
        let (captured, finishCapture) = AsyncStream<Void>.makeStream()
        session.markedFrame = { _ in
            capture.yield()
            for await _ in captured { break }
            return nil
        }
        chat.aim = .clip("fq-clip-1")
        let sending = Task { await chat.send("Trim the pauses.") }
        for await _ in entered { break }
        let row = try #require(editor.project.agentThread?.turns.last)
        #expect(row.request.aim == .clip("fq-clip-1"))
        let mark = try #require(AgentAim.mark("fq-clip-2", seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)),
                                              project: editor.project))
        chat.aim = mark
        await chat.send("Blur this.", steer: true)
        chat.clearAim()
        release.yield(())
        release.finish()
        for await _ in capturing { break }
        // A hand edit while the marked picture is taken, then Stop before the steer goes out.
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        chat.syncProject()
        chat.stop()
        finishCapture.yield()
        finishCapture.finish()
        await sending.value
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 2)
        #expect(chat.quote.map(\.request.text) == ["Blur this."])
        #expect(editor.project.agentThread?.turns.first { $0.id == row.id }?.request.aim == .clip("fq-clip-1"))

        undo.undo()
        #expect(!editor.project.edits.cutWordIds.contains(word))
        let restored = try #require(editor.project.agentThread?.turns.first { $0.id == row.id })
        #expect(restored.request.aim == .clip("fq-clip-1"))
        #expect(restored.state == .stopped)
        #expect(chat.quote.map(\.request.text) == ["Blur this."])
        #expect(chat.openQuestions.contains { $0.turn == card.turn })
        #expect(chat.questionReason(for: card) == nil)
    }
    #endif

    /// r20 Z1 (X1, CREATORVIEW3): a steer delivered at the gate is on the row while its request is out. Clip 2 has a question
    /// open; a send on Clip 1 is steered to Clip 2 and the next check passes. While step 2's reply is held, the transcript,
    /// the Working row and the clip highlight say Clip 2 and Clip 2's card is closed. A hand edit there, Stop and Undo keep
    /// the row on Clip 2.
    @Test(.timeLimit(.minutes(5))) func aDeliveredSteerIsOnTheRowAndTheWorkingRowWhileItsRequestIsOut() async throws {
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let (firstEntered, firstStarted) = AsyncStream<Void>.makeStream()
        let (firstReleased, firstRelease) = AsyncStream<Void>.makeStream()
        let (secondEntered, secondStarted) = AsyncStream<Void>.makeStream()
        let (secondReleased, secondRelease) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(working, entered: firstStarted, released: firstReleased),
                                                   held(working, entered: secondStarted, released: secondReleased),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        chat.aim = .clip("fq-clip-2")
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        #expect(card.scope == .clip("fq-clip-2"))
        chat.aim = .clip("fq-clip-1")
        let sending = Task { await chat.send("Trim the pauses.") }
        for await _ in firstEntered { break }
        let row = try #require(editor.project.agentThread?.turns.last)
        #expect(row.request.aim == .clip("fq-clip-1"))
        chat.aim = .clip("fq-clip-2")
        await chat.send("Work on this clip instead.", steer: true)
        chat.clearAim()
        firstRelease.yield(())
        firstRelease.finish()
        for await _ in secondEntered { break }
        var spins = 0
        while chat.turns.first(where: { $0.id == row.id })?.request.aim != .clip("fq-clip-2"), spins < 200 {
            spins += 1
            await Task.yield()
        }
        #expect(chat.turns.first { $0.id == row.id }?.request.aim == .clip("fq-clip-2"))
        #expect(!chat.openQuestions.contains { $0.turn == card.turn })
        #expect(chat.workingRows.map(\.id) == [row.id])
        #expect(chat.workingRows.map(\.scopeLabel) == [chat.scopeLabel(.clip("fq-clip-2"))])
        #expect(chat.activeWorkerClipIDs == ["fq-clip-2"])
        // A hand edit while that request is out, then Stop and Undo.
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        chat.syncProject()
        chat.stop()
        secondRelease.yield(())
        secondRelease.finish()
        await sending.value
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 3)
        #expect(editor.project.agentThread?.turns.first { $0.id == row.id }?.request.aim == .clip("fq-clip-2"))
        undo.undo()
        #expect(!editor.project.edits.cutWordIds.contains(word))
        let restored = try #require(editor.project.agentThread?.turns.first { $0.id == row.id })
        #expect(restored.request.aim == .clip("fq-clip-2"))
        #expect(!chat.openQuestions.contains { $0.turn == card.turn })
    }

    /// r20 Z4 (X6): an answer that went out keeps its card closed. Clip 1's card is answered; while the answer's first step
    /// is out, a steer moves the run to Clip 2 and goes out with step 2, and the run finishes. Clip 1's card stays closed and
    /// a second click on it sends no second answer.
    @Test(.timeLimit(.minutes(5))) func anAnswerThatWentOutKeepsItsCardClosedAfterASteerMovesItsRow() async throws {
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(working, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) },
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = .clip("fq-clip-1")
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        let answering = Task { await chat.answer("Yes", to: card.turn) }
        for await _ in entered { break }
        chat.aim = .clip("fq-clip-2")
        await chat.send("Do the other clip too.", steer: true)
        chat.clearAim()
        release.yield(())
        release.finish()
        #expect(await answering.value)
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 3)
        #expect(editor.project.agentThread?.turns.first { $0.request.text == "Yes" }?.request.aim == .clip("fq-clip-2"))
        #expect(!chat.openQuestions.contains { $0.turn == card.turn })
        // The closed card sends nothing: no second request answers that question.
        #expect(await chat.answer("No", to: card.turn) == false)
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 3)
        #expect(!chat.openQuestions.contains { $0.turn == card.turn })
    }

    /// r21 A3 (AA4, ANSWERSWARNINGS1): a running answer keeps its card closed, even across Undo. Clip 1's card is answered; a
    /// steer moves the answer to Clip 2 and goes out with step 2. Cmd-Z while step 2 is out restores a snapshot without the
    /// answer's row, so the question reads open again, but the card stays blocked and names where its answer works. A second
    /// click sends nothing, and a message typed on Clip 1 waits as an ordinary message rather than answering the question
    /// again. Nothing else goes out until the answer's step ends.
    @Test(.timeLimit(.minutes(5))) func undoAfterASteerMovesARunningAnswerKeepsItsCardBlocked() async throws {
        let working: JSONValue = .object(["say": .string("Working."), "calls": .array([]), "done": .bool(false)])
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let (enteredSecond, startedSecond) = AsyncStream<Void>.makeStream()
        let (releasedSecond, releaseSecond) = AsyncStream<Void>.makeStream()
        let (enteredFourth, startedFourth) = AsyncStream<Void>.makeStream()
        let finished: ScriptedConnector.Reply = { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }
        let fourth: ScriptedConnector.Reply = { _, model in
            startedFourth.yield(())
            startedFourth.finish()
            return RawCompletion(object: Self.doneReply, model: model, stop: .complete)
        }
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   held(working, entered: started, released: released),
                                                   held(Self.doneReply, entered: startedSecond, released: releasedSecond),
                                                   fourth, finished])
        let editor = try openFiveQuestions(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        chat.aim = .clip("fq-clip-1")
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        // An undoable edit whose snapshot already holds the question.
        let word = try #require(editor.project.transcript?.words.first?.id)
        var cut = editor.project
        cut.edits.cutWordIds.append(word)
        undo.beginUndoGrouping()
        editor.replace(cut, name: "Cut word")
        undo.endUndoGrouping()
        let answering = Task { await chat.answer("Yes", to: card.turn) }
        for await _ in entered { break }
        chat.aim = .clip("fq-clip-2")
        await chat.send("Do the other clip too.", steer: true)
        chat.clearAim()
        release.yield(())
        release.finish()
        for await _ in enteredSecond { break }
        // r22 B5 (CC4) & #138: the card names where its own answer works, and Undo waits while the answer runs.
        let workingOn = "Claude is working on \(chat.scopeLabel(.clip("fq-clip-2")))."
        #expect(chat.questionReason(for: card) == workingOn)
        #expect(editor.undoReason == "Stop the running turn to undo.")
        undo.undo()
        #expect(editor.project.edits.cutWordIds.contains(word))
        #expect(chat.questionReason(for: card) == workingOn)
        #expect(chat.answerableQuestions.isEmpty)
        #expect(!(await chat.answer("No", to: card.turn)))
        chat.aim = .clip("fq-clip-1")
        await chat.send("Make it warmer.")
        chat.clearAim()
        // The answer has moved to Clip 2 (#145), so Clip 1 is free: the new message goes out, and it is not another answer.
        for await _ in enteredFourth { break }
        #expect(await connector.requests.count == 4)
        releaseSecond.yield(())
        releaseSecond.finish()
        #expect(await answering.value)
        await chat.waitUntilIdle()
        #expect(chat.questionReason(for: card) == "A later request came after this question.")
        let requests = await connector.requests
        #expect(requests.count == 4)
        #expect(!requests.contains { $0.instruction.contains("My answer: No") })
        #expect(requests.last?.instruction.contains("Make it warmer.") == true)
        #expect(requests.last?.instruction.contains("You asked:") == false)
    }

    /// #114 W2, r16 (decision 1): Stop while an answer is checked holds the answer behind Run on with its question. The
    /// card is disabled and says why; removing the held row makes it answerable again, and its next answer carries the
    /// question.
    @Test func aStoppedAnswerHoldsTheCardUntilItsRowIsRemoved() async throws {
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let checks = Count()
        let connector = ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.openingQuestion, model: model, stop: .complete) },
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }],
                                          availability: {
            guard checks.next() == 2 else { return .ready }
            checkStarted.yield(())
            for await _ in checked { break }
            return .ready
        })
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        let asked = try #require(chat.turns.last)
        let card = try #require(chat.questionCard(for: asked))
        let answering = Task { await chat.answer("Yes", to: card.turn) }
        for await _ in checking { break }
        chat.stop()
        finishCheck.yield(())
        finishCheck.finish()
        _ = await answering.value
        await chat.waitUntilIdle()
        #expect(chat.quote.isEmpty)
        let held = try #require(chat.queuedBubbles.first { $0.text == "Yes" })
        #expect(chat.questionReason(for: card) == AgentChatViewModel.answerHeldReason)
        #expect(chat.answerableQuestions.isEmpty)
        // r17 (R7): the inbox renders and counts none, and the transcript keeps the card.
        #expect(chat.inboxQuestions.isEmpty && chat.needsYouCount == chat.waitingReviewRows.count)
        #expect(chat.questionCard(for: asked) != nil)
        #expect(!(await chat.answer("No", to: card.turn)))

        #expect(chat.removeQueued(id: held.id))
        #expect(chat.questionReason(for: card) == nil)
        #expect(await chat.answer("No", to: card.turn))
        await chat.waitUntilIdle()
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked: \u{201C}Open on the result?\u{201D} My answer: No") == true)
    }

    #if DEBUG
    /// #114 W4: a question is said when its card first can answer. One a queued request supersedes at once is never said.
    @Test func aQuestionSupersededByAQueuedRequestIsNeverAnnounced() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let editor = try open(ScriptedConnector(script: [held(Self.openingQuestion, entered: started, released: released),
                                                         { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }]))
        defer { editor.close() }
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Add a warm music bed.")
        release.yield()
        release.finish()
        await running.value
        #expect(chat.turns.last?.request.text == "Add a warm music bed.")
        #expect(chat.reviewQuestion == nil)
        #expect(editor.announcements.contains { $0.contains(" asks") } == false)
    }
    #endif

    /// #114 A1: a question turn's card stays answerable through row review. Undo one of its two rows, Undo restores it, then
    /// undo both: the card answers each time, and the answer carries the question.
    @Test func aQuestionTurnKeepsItsCardThroughRowUndo() async throws {
        let asking: JSONValue = .object([
            "say": .string("Two cuts are on the card."), "done": .bool(false),
            "calls": .array([proposal("First cut", word: 14), proposal("Second cut", word: 20)]),
            "question": .object(["text": .string("Add captions?"), "answers": .array([.string("Yes"), .string("No")])])])
        let connector = ScriptedConnector(replies: [asking, Self.doneReply])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        await chat.send("Make two cuts.")
        guard case .question = chat.status else { Issue.record("Expected a question, got \(chat.status)"); return }
        let asked = try #require(chat.turns.last)
        #expect(asked.changes.count == 2)
        let first = try #require(asked.changes.first?.id)
        let second = try #require(asked.changes.last?.id)

        undo.beginUndoGrouping()
        chat.undo(asked.id, change: first)
        undo.endUndoGrouping()
        let partly = try #require(chat.turns.last)
        #expect(partly.state == .partial)
        #expect(chat.question(for: partly)?.text == "Add captions?")
        #expect(chat.questionReason(for: partly) == nil)
        undo.undo()
        #expect(chat.question(for: try #require(chat.turns.last)) != nil)
        for change in [first, second] {
            undo.beginUndoGrouping()
            chat.undo(asked.id, change: change)
            undo.endUndoGrouping()
        }
        let undone = try #require(chat.turns.last)
        #expect(undone.state == .undone)
        #expect(chat.reviewQuestion?.text == "Add captions?")

        await chat.answer("Yes")
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked: “Add captions?” My answer: Yes") == true)
    }

    #if DEBUG
    /// The latest question disabled by an unavailable connector: a message queued behind it failed its own check.
    private func questionBehindAnUnavailableCheck() async throws -> EditorModel {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let checks = Count()
        let editor = try open(ScriptedConnector(script: [held(Self.openingQuestion, entered: started, released: released),
                                                         { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }],
                                                availability: { checks.next() == 2 ? .unavailable(reason: "Claude Code is signed out.") : .ready }))
        let chat = editor.agentChat
        let running = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        await chat.send("Make it shorter.")
        release.yield()
        release.finish()
        await running.value
        #expect(chat.reviewQuestion == nil)
        #expect(editor.announcements.contains { Self.asksOpenOnTheResult($0) } == false)
        return editor
    }

    /// #114 A2: a question its connector kept from answering is said once when a connector check finds it ready again.
    @Test func aQuestionIsAnnouncedWhenItsConnectorIsReadyAgain() async throws {
        let editor = try await questionBehindAnUnavailableCheck()
        defer { editor.close() }
        let chat = editor.agentChat
        let provider = try #require(chat.provider)
        await chat.refreshProvider(provider, using: ScriptedConnector(replies: []))
        #expect(chat.reviewQuestion?.text == "Open on the result?")
        await chat.refreshProvider(provider, using: ScriptedConnector(replies: []))
        #expect(editor.announcements.filter { Self.asksOpenOnTheResult($0) }.count == 1)
    }

    /// #114 A2: a question its connector kept from answering is said once when the creator picks a ready AI.
    @Test func aQuestionIsAnnouncedWhenAReadyAIIsPicked() async throws {
        let editor = try await questionBehindAnUnavailableCheck()
        defer { editor.close() }
        let chat = editor.agentChat
        let original = chat.provider?.id
        let others = chat.providers.filter { $0.id != original && AgentChatViewModel.supports($0) }
        let replacement = try #require(others.first { chat.providerReason($0) == nil })
        editor.app.connectorOverride = { _ in ScriptedConnector(replies: [Self.doneReply]) }
        chat.selectProvider(replacement)
        #expect(chat.reviewQuestion?.text == "Open on the result?")
        #expect(editor.announcements.filter { Self.asksOpenOnTheResult($0) }.count == 1)
    }
    #endif

    /// #114 A4, r16: a message queued behind a stopped chip outlasts the chip's own send as a held row (#112).
    @Test func aMessageQueuedBehindAStoppedChipSendIsHeld() async throws {
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let checks = Count()
        let editor = try open(ScriptedConnector(script: [{ _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }],
                                                availability: {
            guard checks.next() == 1 else { return .ready }
            checkStarted.yield(())
            for await _ in checked { break }
            return .ready
        }))
        defer { editor.close() }
        let chat = editor.agentChat
        let chip = try #require(chat.chips.first { $0.id == "shape-showreel" })
        let using = Task { await chat.useChip(chip) }
        for await _ in checking { break }
        await chat.send("Make it shorter.")
        chat.stop()
        finishCheck.yield(())
        finishCheck.finish()
        await using.value
        // r16 (decision 2): Stop holds what hadn't gone out. The chip's request and the message behind it are held rows
        // behind Run on; nothing is quoted.
        #expect(chat.quote.isEmpty)
        #expect(chat.turns.isEmpty && chat.queuedBubbles.count == 2)
        #expect(chat.queuedBubbles.last?.text == "Make it shorter.")
        #expect(chat.queueRunOn != nil)
    }

    /// Holds the connector's check each time a test arms it, so a chip send waits in its check (#114 round 12).
    private final class CheckGate: @unchecked Sendable {
        private typealias Round = (entered: AsyncStream<Void>.Continuation, release: AsyncStream<Void>)
        private let lock = NSLock()
        private var armed: Round?

        func arm() -> (entered: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
            let (entered, enter) = AsyncStream<Void>.makeStream()
            let (release, releasing) = AsyncStream<Void>.makeStream()
            lock.withLock { armed = (enter, release) }
            return (entered, releasing)
        }

        func check() async -> ConnectorStatus {
            let round: Round? = lock.withLock {
                defer { armed = nil }
                return armed
            }
            guard let round else { return .ready }
            round.entered.yield(())
            for await _ in round.release { break }
            return .ready
        }
    }

    #if DEBUG
    /// Puts `text` in the quote as a request the session handed back. r16: a Stop now holds what hadn't gone out (#112), so
    /// the notice tests below take their quote entry from the session's hand-back seam.
    private func quoteAnUnsentRequest(_ chat: AgentChatViewModel, text: String) {
        chat.quoteForTesting([.init(request: .init(text: text), reason: AgentChatSession.stoppedBeforeSentReason, key: "unsent-\(text)",
                                    sequence: 1)])
    }

    /// #114 C3, XT1: a refusal under the quote is a passing line. A successful decision removes it, and the quote stays until
    /// the creator dismisses it.
    @Test func aDecisionClearsTheRefusalAndKeepsTheQuote() async throws {
        let gate = CheckGate()
        let proposed = reply([proposal("Result", word: 14), proposal("Follow-up", word: 9)])
        let editor = try open(ScriptedConnector(script: [{ _, model in RawCompletion(object: proposed, model: model, stop: .complete) }],
                                                availability: { await gate.check() }))
        defer { editor.close() }
        let chat = editor.agentChat
        quoteAnUnsentRequest(chat, text: "Make it shorter.")
        await chat.send("Make two clips.")
        let turn = try #require(chat.turns.last)
        #expect(turn.state == .pending)
        chat.undo("t-missing")
        #expect(chat.notice != nil)
        chat.keep(turn.id)
        #expect(chat.turns.last?.state == .kept)
        #expect(chat.notice == nil)
        #expect(chat.quoteNotice == AgentChatSession.notSentNotice(["Make it shorter."]))
        #expect(chat.dismissQuoted(key: try #require(chat.quote.first).key))
        #expect(chat.quoteNotice == nil)
    }

    /// #114 XT2: a missing-words notice under the quote clears when the creator picks new words, and the quote stays.
    @Test func aMissingWordsNoticeUnderTheQuoteClearsWhenNewWordsArePicked() async throws {
        let gate = CheckGate()
        let editor = try open(ScriptedConnector(script: [], availability: { await gate.check() }))
        defer { editor.close() }
        let chat = editor.agentChat
        quoteAnUnsentRequest(chat, text: "Make it shorter.")
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        var next = editor.project
        next.transcript?.words.removeAll { $0.id == "w12" }
        _ = try #require(editor.replace(next, name: "Remove the word"))
        #expect(chat.notice == "The words you pointed at are gone. Aiming at the clip.")
        chat.aim = try #require(editor.chatWordAim(["w13"]))
        #expect(chat.notice == nil)
        #expect(chat.quoteNotice == AgentChatSession.notSentNotice(["Make it shorter."]))
    }
    #endif

    /// #114 C5, r16: two requests that weren't sent are both kept, even when they say the same thing: Stop holds each as its
    /// own row (#112).
    @Test func twoUnsentRequestsWithTheSameWordsAreBothHeld() async throws {
        let gate = CheckGate()
        let editor = try open(ScriptedConnector(script: [], availability: { await gate.check() }))
        defer { editor.close() }
        let chat = editor.agentChat
        let round = gate.arm()
        let chip = try #require(chat.chips.first { $0.id == "shape-showreel" })
        let using = Task { await chat.useChip(chip) }
        for await _ in round.entered { break }
        await chat.send("Shorten this.")
        await chat.send("Shorten this.")
        chat.stop()
        round.release.yield(())
        await using.value
        #expect(chat.quote.isEmpty)
        let held = chat.queuedBubbles.filter { $0.text == "Shorten this." }
        #expect(held.count == 2 && Set(held.map(\.id)).count == 2)
    }

    /// #114 T5, round 8: a typed answer with a picture mark, a word selection and a second clip meets the key approval.
    /// The composer clears as for any send, the request waits in the queue as it was sent, and after Allow it goes out
    /// carrying all three and the question.
    @Test func anAnswersMarkWordsAndClipGoOutAfterTheKeyApproval() async throws {
        let connector = ScriptedConnector(replies: [Self.openingQuestion, Self.doneReply])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        await connector.setSignIn("api_key")
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let mark = try #require(AgentAim.mark(editor.renderedActiveClipID, seconds: 1, shape: shape, project: editor.project))
        let clip = try #require(editor.project.edits.clips.first { $0.id == editor.renderedActiveClipID })
        let other = try #require(editor.project.edits.clips.first { $0.id != clip.id })
        let words = AgentTurn.Context(kind: .words, clipId: clip.id, startWordId: clip.startWordId, endWordId: clip.startWordId)
        let second = AgentTurn.Context(kind: .clip, clipId: other.id)
        chat.aim = mark
        chat.attachSelection([words], adding: false)
        chat.attach(second)
        chat.draft = "Yes, open on the result."
        await chat.submitDraft()
        guard case .approvalRequired(let approval) = chat.status else { Issue.record("Expected the approval, got \(chat.status)"); return }
        #expect(chat.draft.isEmpty)
        #expect(chat.attachments.isEmpty)
        #expect(await connector.requests.count == 1)

        await chat.respond(approval, allow: true)
        let requests = await connector.requests
        #expect(requests.count == 2)
        let instruction = requests.last?.instruction ?? ""
        #expect(instruction.contains("You asked: “Open on the result?” My answer: Yes, open on the result."))
        #expect(instruction.contains("\"kind\":\"mark\""))
        #expect(instruction.contains("\"kind\":\"words\""))
        #expect(instruction.contains(other.id))
        let sent = chat.turns.last?.request
        #expect(sent?.context == [words, second])
        #expect(sent?.aim == mark.resolvingMark(in: editor.project))
        #expect(chat.status == .finished)
    }

    /// #114 round 8: the model changed while the request was out. The question it then asks stays answerable, and the
    /// answer goes out on the model selected now, carrying the question.
    @Test func aModelChangeDuringARequestKeepsTheQuestionItAsks() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let connector = ScriptedConnector(script: [held(Self.openingQuestion, entered: started, released: released),
                                                   { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) }])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        let asking = Task { await chat.send("Tighten the opening.") }
        for await _ in entered { break }
        let provider = try #require(chat.provider)
        let current = editor.app.effectiveModel(for: provider)
        let other = try #require(provider.models.first { $0.id != current && !editor.app.modelUnavailable($0.id, for: provider) })
        editor.app.chooseModel(other.id, for: provider)
        release.yield()
        release.finish()
        await asking.value
        let asked = try #require(chat.turns.last)
        #expect(asked.state != .stopped)
        #expect(chat.reviewQuestion?.text == "Open on the result?")
        await chat.answer("Yes")
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(chat.turns.last?.model == other.id)
        #expect(requests.last?.instruction.contains("You asked: “Open on the result?” My answer: Yes") == true)
    }

    /// #114 R8: “Revising…” follows the request actually being checked. A clip-only request queued behind a Revise doesn't
    /// keep the Revise's row revising while its own check runs.
    @Test func revisingFollowsTheQueuedRequestBeingChecked() async throws {
        let args = try twoOpenings()
        let versions: JSONValue = .object(["say": .string("Two openings are on the card."), "done": .bool(true),
                                           "calls": .array([.object(["tool": .string("propose_timeline"), "args": args])])])
        let hold = CheckHold()
        let (checks, checked) = AsyncStream<Void>.makeStream()
        let (releases, releaseCheck) = AsyncStream<Void>.makeStream()
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        defer { checked.finish(); releaseCheck.finish(); release.finish() }
        let connector = ScriptedConnector(script: [
            { _, model in RawCompletion(object: versions, model: model, stop: .complete) },
            held(Self.doneReply, entered: started, released: released),
            { _, model in RawCompletion(object: Self.doneReply, model: model, stop: .complete) },
        ], availability: {
            guard await hold.take() else { return .ready }
            checked.yield()
            var wait = releases.makeAsyncIterator()
            _ = await wait.next()
            return .ready
        })
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Give me two ways to open this clip.")
        let row = try #require(chat.waitingReviewRows.first { $0.change.hasAlternates })
        chat.openReviewRow(row)
        chat.reviseChangeCard(row)
        let revising = Task { await chat.send("Make the opening tighter.") }
        for await _ in entered { break }
        #expect(chat.revisingChanges == [row.cursor])
        let clip = try #require(editor.project.edits.clips.first?.id)
        await chat.send("Tidy the ending.", aim: .clip(clip))
        await hold.arm()
        release.yield()
        var checking = checks.makeAsyncIterator()
        _ = await checking.next()
        #expect(chat.isRunning)
        #expect(chat.revisingChanges.isEmpty)
        releaseCheck.yield()
        await revising.value
    }

    #if DEBUG
    /// #114 round 8: switching projects after a question saves the outgoing project with the question's turn as it ended.
    /// The bytes on disk are read back, not the source order.
    @Test func switchingProjectsSavesTheQuestionTurnAsItEnded() async throws {
        _ = NSApplication.shared
        let connector = ScriptedConnector(replies: [Self.openingQuestion])
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        app.set("llm.connector", .string(connector.id.rawValue))
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("projects/clip-from-long-take.voxclip")))
        let folder = dataRoot.resolvingSymlinksInPath().appendingPathComponent("switch-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("first.voxclip"), second = folder.appendingPathComponent("second.voxclip")
        var other = project
        other.id = UUID().uuidString.lowercased()
        try await JSONProjectStore().save(project, to: first)
        try await JSONProjectStore().save(other, to: second)
        func document(_ url: URL) throws -> VoxClipDocument {
            let document = VoxClipDocument()
            try document.read(from: url, ofType: "com.voxconvo.voxclip.project")
            document.fileURL = url
            return document
        }
        await app.shell.attachForTesting(try document(first))
        let editor = try #require(app.shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        await editor.agentChat.send("Tighten the opening.")
        guard case .question = editor.agentChat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(editor.agentChat.turns.last)
        #expect(asked.state != .running)

        #expect(await app.shell.replaceProject(with: try document(second)))
        let saved = try JSONProjectStore.decode(Data(contentsOf: first))
        #expect(saved.agentThread?.turns.first { $0.id == asked.id }?.state == asked.state)
        _ = await app.shell.closeProject()
    }
    #endif

    private actor CheckHold {
        private var armed = false
        func arm() { armed = true }
        func take() -> Bool { defer { armed = false }; return armed }
    }

    #if DEBUG
    /// #114 W4: a three-version card with wrapping labels, in the narrowest Stage with the timeline at its floor while a card
    /// is open, keeps its action row inside the space it is given; its body scrolls instead, and the canvas keeps room.
    @Test func aTallCardKeepsItsActionsInsideTheMinimumStage() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-card-fit-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        let shared = try SharedResources.locate()
        let basis = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/clip-from-long-take.voxclip")))
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = basis.transcript?.words.filter { $0.kind == .word } ?? []
        try #require(words.count >= 3)
        var patches: [[AgentPatch]] = []
        for index in 0..<3 {
            var cut = basis
            cut.edits.cutWordIds = [words[index].id]
            patches.append(try #require(AgentTurns.change(from: basis, to: cut, id: "v\(index)", label: "V", undoName: "Cut")?.patch))
        }
        let labels = ["Open on the moment the client finally signed after three long weeks of calls",
                      "Open on the partner who sells the work before anyone asks them for it",
                      "Open on the simple takeaway that every small studio should hear first"]
        var change = AgentChange(id: "t1-c1", label: "Hook", undoName: "Agent edit", state: .applied, patch: patches[0],
                                 review: .needsYou, version: 1,
                                 alternates: [.init(id: "A", label: labels[0], patch: patches[0],
                                                    check: "The opening runs long before the first word lands on the beat."),
                                              .init(id: "B", label: labels[1], patch: patches[1]),
                                              .init(id: "C", label: labels[2], patch: patches[2])],
                                 chosenAlternate: "A")
        change.clipId = clipID
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Three hooks"),
                             connector: "fixture", model: "fixture", state: .pending, changes: [change])
        var applied = basis
        applied.edits.cutWordIds = [words[0].id]
        let proposed = try AgentTurns.record(turn, in: applied, threadId: "fixture")
        await app.shell.attachForTesting(VoxClipDocument(project: proposed, demo: true), selection: .clip(clipID), preview: DemoPreviewEngine())
        let editor = try #require(app.shell.editor)
        defer { editor.close() }
        let chat = editor.agentChat
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)

        let stage = CGSize(width: WorkspaceLayout.rightRange.lowerBound, height: 180)
        let panel = NSHostingView(rootView: ChangeCardHost(card: AgentEditCard(chat: chat, row: row)).frame(width: stage.width, height: stage.height))
        panel.frame = CGRect(origin: .zero, size: stage)
        let window = NSWindow(contentRect: panel.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = panel
        defer { window.close() }
        panel.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let host = try #require(views(panel).first { $0.identifier == ChangeCardHost.identifier })
        let visible = host.convert(host.bounds, to: nil).intersection(panel.convert(panel.bounds, to: nil))
        let natural = NSHostingController(rootView: AgentEditCard(chat: chat, row: row))
            .sizeThatFits(in: CGSize(width: stage.width, height: .greatestFiniteMagnitude))
        // The card doesn't fit whole here, so this is the case where it must scroll.
        #expect(visible.height < natural.height)
        let thread = NSHostingView(rootView: AgentChatView(chat: chat, shell: app.shell).frame(width: 380, height: 640))
        thread.frame = NSRect(x: 0, y: 0, width: 380, height: 640)
        thread.layoutSubtreeIfNeeded()
        #expect(views(thread).filter { $0.identifier == ChangeCardHost.identifier }.count == 1)
        let panelFrame = panel.convert(panel.bounds, to: nil)
        let hostFrame = host.convert(host.bounds, to: nil)
        #expect(hostFrame.minY >= panelFrame.minY - 0.5 && hostFrame.maxY <= panelFrame.maxY + 0.5, "\(hostFrame) in \(panelFrame)")
        #expect(views(host).contains { $0 is NSScrollView })
        // The card's controls outside its scrolling body are its action row: Compare, Next version, Revise, Undo and Keep.
        let actions = host.subviews.filter { view in !views(view).contains { $0 is NSScrollView } && !view.frame.isEmpty }
        #expect(actions.count >= 3)
        for action in actions {
            #expect(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(action.frame), "\(action.frame) outside \(host.bounds)")
        }
    }

    /// #114 X9: at the minimum timeline height only the card's action row is pinned. A three-conflict undo confirmation and
    /// its current values scroll with the body, and the action row stays inside the card, never left of its edge.
    @Test func anUndoConfirmationScrollsWithTheCardBodyAtTheMinimumStage() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-card-undo-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        let shared = try SharedResources.locate()
        let basis = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/clip-from-long-take.voxclip")))
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = basis.transcript?.words.filter { $0.kind == .word } ?? []
        try #require(words.count >= 3)
        var agent = basis
        agent.edits.cutWordIds = [words[0].id]
        agent.edits.clips[0].title = "The opening the agent picked after a long look at the take"
        agent.edits.pauseKeepSeconds = 0.25
        let change = try #require(try AgentTurns.change(from: basis, to: agent, id: "t1-c1", label: "Tighten", undoName: "Agent edit"))
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Tighten it"),
                             connector: "fixture", model: "fixture", state: .pending, changes: [change])
        var live = try AgentTurns.record(turn, in: agent, threadId: "fixture")
        // The creator changed every path afterwards, so Undo conflicts on all three.
        live.edits.cutWordIds = [words[2].id]
        live.edits.clips[0].title = "The creator's own title for this clip, long enough to wrap more than once in a narrow Stage"
        live.edits.pauseKeepSeconds = 0.4
        await app.shell.attachForTesting(VoxClipDocument(project: live, demo: true), selection: .clip(clipID), preview: DemoPreviewEngine())
        let editor = try #require(app.shell.editor)
        defer { editor.close() }
        let chat = editor.agentChat
        let row = try #require(chat.reviewRows.first { $0.change.id == "t1-c1" })
        chat.openReviewRow(row)

        let stage = CGSize(width: WorkspaceLayout.rightRange.lowerBound, height: 180)
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        var windows: [NSWindow] = []
        defer { windows.forEach { $0.close() } }
        /// The card as the minimum Stage lays it out now: its host, its scrolling body and the views pinned outside it.
        func render() throws -> (host: NSView, scroll: NSScrollView, pinned: [NSView], fits: Bool) {
            let panel = NSHostingView(rootView: ChangeCardHost(card: AgentEditCard(chat: chat, row: row)).frame(width: stage.width, height: stage.height))
            panel.frame = CGRect(origin: .zero, size: stage)
            let window = NSWindow(contentRect: panel.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = panel
            windows.append(window)
            panel.layoutSubtreeIfNeeded()
            let host = try #require(views(panel).first { $0.identifier == ChangeCardHost.identifier })
            let scroll = try #require(views(host).compactMap { $0 as? NSScrollView }.first)
            let pinned = host.subviews.filter { view in !views(view).contains { $0 is NSScrollView } && !view.frame.isEmpty }
            let panelFrame = panel.convert(panel.bounds, to: nil)
            let hostFrame = host.convert(host.bounds, to: nil)
            let fits = hostFrame.minY >= panelFrame.minY - 0.5 && hostFrame.maxY <= panelFrame.maxY + 0.5
            return (host, scroll, pinned, fits)
        }
        let plain = try render()
        chat.undo(row.turnID, change: row.change.id)
        let plan = try #require(chat.undoConfirmation)
        #expect(plan.conflictingPaths.count == 3)
        let confirming = try render()

        #expect(confirming.fits)
        // The confirmation, its explanation and its three current values are in the scrolling body; nothing of it is pinned.
        let plainBody: CGFloat = plain.scroll.documentView?.frame.height ?? 0
        let confirmingBody: CGFloat = confirming.scroll.documentView?.frame.height ?? 0
        #expect(confirmingBody > plainBody)
        #expect(confirming.pinned.count == plain.pinned.count)
        #expect(confirming.pinned.count >= 2)
        for view in confirming.pinned {
            #expect(confirming.host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(view.frame), "\(view.frame) outside \(confirming.host.bounds)")
        }
    }
    #endif

    /// #114 S8: a Rewrite purchase that settles after its offer was declined is recorded by the offer's ID, and the asset
    /// is kept.
    @Test func lateReceiptForADeclinedOfferIsRecorded() throws {
        let editor = try open()
        defer { editor.close() }
        let basis = editor.project
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = editor.words
        var projectA = basis
        projectA.edits.cutWordIds = [words[0].id]
        let patchA = try #require(AgentTurns.change(from: basis, to: projectA, id: "a", label: "A", undoName: "Cut")?.patch)
        let voiceOffer = AgentTurn.Offer(id: "t1-o1", kind: .revoice, label: "Revoice in Rewrite", quoteUSD: "0.05",
                                         state: .declined, target: clipID, brief: "Spoken line", words: [words[0].id])
        var change = AgentChange(id: "t1-c1", label: "Hook", undoName: "Agent edit", state: .applied, patch: patchA,
                                 review: .needsYou, version: 1)
        change.clipId = clipID
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Cut the first word"),
                             connector: "fixture", model: "fixture", state: .pending, changes: [change], offers: [voiceOffer])
        editor.replace(try AgentTurns.record(turn, in: projectA, threadId: "fixture"), name: "Chat proposal", fromAgentChat: true)
        let chat = editor.agentChat

        chat.recordPurchase(offerID: voiceOffer.id, assetID: "take-b", title: voiceOffer.label, usd: Decimal(string: "0.04")!, continuing: true)
        let after = try #require(editor.project.agentThread?.turns.first)
        #expect(after.offers.first?.state == .bought)
        #expect(after.offers.first?.assetId == "take-b")
        #expect(after.events.contains { $0.kind == .bought })
    }

    @Test(.paidVersionsOn) func paidReceiptAloneDoesNotUnlockCardShortcuts() async throws {
        let editor = try await PaidVersionServiceTests.editorForReplay(music: false)
        defer { editor.close(); try? FileManager.default.removeItem(at: editor.app.locations.root) }
        let chat = editor.agentChat
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)
        let id = try #require(chat.activeAlternate(for: row)?.offerId)
        chat.recordPurchase(offerID: id, assetID: "saved", title: "Take", usd: 0.05)
        let bought = try #require(chat.openChange)
        #expect(chat.keepCardReason(bought) == "Generate this version before keeping it.")
        #expect(editor.changePreviewReason(for: row.cursor) == "Generate to hear this version first.")
        _ = chat.handleChangeKey("k")
        _ = chat.handleChangeKey("\\")
        #expect(chat.openChange?.state == .needsYou)
        #expect(editor.changePreviewCursor == nil)
        #expect(chat.handleChangeKey("tab", focusInCard: true))
        #expect(chat.activeAlternateID(for: bought) == "B")
    }

    @Test func alternateVersionsCardTabCompareKeepAndDoneRow() throws {
        let editor = try open()
        defer { editor.close() }
        let basis = editor.project
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = editor.words
        try #require(words.count >= 6)

        var projectA = basis
        projectA.edits.cutWordIds = [words[0].id]
        var projectB = basis
        projectB.edits.cutWordIds = [words[1].id]
        var projectC = basis
        projectC.edits.cutWordIds = [words[2].id]
        let patchA = try #require(AgentTurns.change(from: basis, to: projectA, id: "a", label: "A", undoName: "Cut")?.patch)
        let patchB = try #require(AgentTurns.change(from: basis, to: projectB, id: "b", label: "B", undoName: "Cut")?.patch)
        let patchC = try #require(AgentTurns.change(from: basis, to: projectC, id: "c", label: "C", undoName: "Cut")?.patch)

        var change = AgentChange(id: "t1-c1", label: "Hook", undoName: "Agent edit", state: .applied, patch: patchA,
                                 review: .needsYou, version: 1,
                                 alternates: [.init(id: "A", label: "First opening line", patch: patchA),
                                              .init(id: "B", label: "Second opening line", patch: patchB),
                                              .init(id: "C", label: "Third opening line", patch: patchC)],
                                 chosenAlternate: "A")
        change.clipId = clipID
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Three hooks"),
                             connector: "fixture", model: "fixture", state: .pending, changes: [change])
        let proposed = try AgentTurns.record(turn, in: projectA, threadId: "fixture")
        editor.replace(proposed, name: "Chat proposal", fromAgentChat: true)
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo

        let chat = editor.agentChat
        let row = try #require(chat.waitingReviewRows.first)
        #expect(chat.reviewMarker(row) == "3 versions")
        let shell = editor.app.shell
        if shell.timelineShown { shell.toggleTimeline() }
        shell.layout.chatVisible = false
        chat.reviewTab = .changes
        chat.openReviewRow(row)
        #expect(!shell.timelineShown)
        #expect(shell.layout.chatVisible)
        #expect(chat.reviewTab == .chat)
        chat.closeChangeCard()
        #expect(chat.reviewTab == .changes)
        chat.openTimelineChange(row.change.id)
        #expect(chat.reviewTab == .chat)
        #expect(!shell.timelineShown)
        #expect(chat.openChange?.change.id == change.id)
        #expect(chat.activeAlternateID(for: row) == "A")
        #expect(chat.keepCardTitle(for: row) == "Keep A  K")
        #expect(chat.keepCardAccessibilityLabel(for: row) == "Keep A, K")

        // Tab cycles A -> B -> C -> A only when focus is inside the card, without mutating the saved project.
        #expect(!chat.handleChangeKey("tab"))
        #expect(chat.activeAlternateID(for: row) == "A")
        let tab1 = chat.handleChangeKey("tab", focusInCard: true)
        #expect(tab1)
        #expect(chat.activeAlternateID(for: row) == "B")
        #expect(chat.keepCardTitle(for: row) == "Keep B  K")
        #expect(chat.keepCardAccessibilityLabel(for: row) == "Keep B, K")
        #expect(editor.project.edits.cutWordIds == projectA.edits.cutWordIds)

        // Before/After on B previews B's temporary snapshot against Before (basis).
        let altSnapB = try editor.agentAlternateSnapshot(cursor: row.cursor, alternateID: "B")
        #expect(altSnapB.project.edits.cutWordIds == projectB.edits.cutWordIds)
        let beforeSnap = try editor.agentBeforeSnapshot()
        #expect(beforeSnap.project.edits.cutWordIds == basis.edits.cutWordIds)
        let toggleToBefore = chat.handleChangeKey("\\")
        #expect(toggleToBefore)
        #expect(editor.agentPreviewMode == .before)
        let toggleToAfterB = chat.handleChangeKey("\\")
        #expect(toggleToAfterB)
        #expect(editor.agentPreviewMode == .proposed)
        #expect(editor.changePreviewAlternateID == "B")

        // Pill click jumps directly to C, then back to B.
        chat.selectChangeAlternate(row, id: "C")
        #expect(chat.activeAlternateID(for: row) == "C")
        #expect(chat.keepCardTitle(for: row) == "Keep C  K")
        let cardHost = NSHostingView(rootView: AgentEditCard(chat: chat, row: row).frame(width: 560))
        cardHost.layoutSubtreeIfNeeded()
        #expect(cardHost.fittingSize.height > 0)
        chat.selectChangeAlternate(row, id: "B")
        #expect(chat.activeAlternateID(for: row) == "B")

        // Keep B applies B, keeps it, and withdraws the others in one undo step.
        undo.beginUndoGrouping()
        let keptHandled = chat.handleChangeKey("k")
        undo.endUndoGrouping()
        #expect(keptHandled)
        #expect(editor.project.edits.cutWordIds == projectB.edits.cutWordIds)
        #expect(editor.project.agentThread?.turns.first?.changes.first?.alternates == nil)

        // Editor Undo restores A and all 3 alternates in one undo step.
        undo.undo()
        #expect(editor.project.edits.cutWordIds == projectA.edits.cutWordIds)
        #expect(editor.project.agentThread?.turns.first?.changes.first?.alternates?.count == 3)

        // Keep B again, then Undo X removes the change cleanly with B applied.
        let reopenedRow = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(reopenedRow)
        chat.selectChangeAlternate(reopenedRow, id: "B")
        undo.beginUndoGrouping()
        let keptAgain = chat.handleChangeKey("k")
        undo.endUndoGrouping()
        #expect(keptAgain)
        let doneAfterKeep = try #require(chat.doneReviewRows.first)
        chat.openReviewRow(doneAfterKeep)
        // Non-alternate card does not steal Tab, even when focus is inside the card or held.
        let tabIgnored = chat.handleChangeKey("tab", focusInCard: true)
        #expect(!tabIgnored)
        #expect(!chat.handleChangeKey("tab", focusInCard: true, isRepeat: true))
        undo.beginUndoGrouping()
        let undoneHandled = chat.handleChangeKey("x")
        undo.endUndoGrouping()
        #expect(undoneHandled)
        #expect(editor.project.edits.cutWordIds == basis.edits.cutWordIds)
    }

    @Test func claudeModeDoneRowShowsOtherVersions() throws {
        let editor = try open()
        defer { editor.close() }
        let basis = editor.project
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = editor.words
        try #require(words.count >= 4)

        var projectA = basis
        projectA.edits.cutWordIds = [words[0].id]
        var projectB = basis
        projectB.edits.cutWordIds = [words[1].id]
        var projectC = basis
        projectC.edits.cutWordIds = [words[2].id]
        let patchA = try #require(AgentTurns.change(from: basis, to: projectA, id: "a", label: "A", undoName: "Cut")?.patch)
        let patchB = try #require(AgentTurns.change(from: basis, to: projectB, id: "b", label: "B", undoName: "Cut")?.patch)
        let patchC = try #require(AgentTurns.change(from: basis, to: projectC, id: "c", label: "C", undoName: "Cut")?.patch)
        var claudeChange = AgentChange(id: "t1-c1", label: "Hook", undoName: "Agent edit", state: .applied, patch: patchA,
                                       review: .kept, version: 1,
                                       alternates: [.init(id: "A", label: "First hook", patch: patchA),
                                                    .init(id: "B", label: "Second hook", patch: patchB),
                                                    .init(id: "C", label: "Third hook", patch: patchC)],
                                       chosenAlternate: "A")
        claudeChange.clipId = clipID
        var turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Pick a hook"),
                             connector: "fixture", model: "fixture", state: .kept, changes: [claudeChange])
        turn.wasKept = true
        let saved = try AgentTurns.record(turn, in: projectA, threadId: "fixture")
        editor.replace(saved, name: "Claude pick", fromAgentChat: true)
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo

        let chat = editor.agentChat
        #expect(chat.waitingReviewRows.isEmpty)
        let doneRow = try #require(chat.doneReviewRows.first)
        #expect(chat.reviewMarker(doneRow) == "2 other versions")
        #expect(doneRow.accessibilityLabel(time: "0:00", marker: chat.reviewMarker(doneRow)) == "0:00, Hook, Kept, 2 other versions")

        chat.openReviewRow(doneRow)
        let host = NSHostingView(rootView: AgentEditCard(chat: chat, row: doneRow).frame(width: 560))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)

        // Switching to free version B from Done enables Keep B as one undo step.
        chat.selectChangeAlternate(doneRow, id: "B")
        #expect(chat.keepCardReason(doneRow) == nil)
        undo.beginUndoGrouping()
        let keptFromDone = chat.handleChangeKey("k")
        undo.endUndoGrouping()
        #expect(keptFromDone)
        #expect(editor.project.edits.cutWordIds == projectB.edits.cutWordIds)
        #expect(chat.reviewMarker(try #require(chat.doneReviewRows.first)) == "Kept")
        undo.undo()
        #expect(editor.project.edits.cutWordIds == projectA.edits.cutWordIds)
        #expect(chat.reviewMarker(try #require(chat.doneReviewRows.first)) == "2 other versions")
    }

    #if DEBUG
    /// #114 A1: Tab cycles versions only while focus is inside a card with versions; outside the card or with Shift-Tab,
    /// ordinary focus traversal stays untouched.
    @Test func tabCyclesVersionsOnlyWhenFocusIsInsideAVersionedCard() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-tab-a1-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        let shared = try SharedResources.locate()
        let basis = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/clip-from-long-take.voxclip")))
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = basis.transcript?.words.filter { $0.kind == .word } ?? []
        try #require(words.count >= 3)

        var projectA = basis
        projectA.edits.cutWordIds = [words[0].id]
        var projectB = basis
        projectB.edits.cutWordIds = [words[1].id]
        let patchA = try #require(AgentTurns.change(from: basis, to: projectA, id: "a", label: "A", undoName: "Cut")?.patch)
        let patchB = try #require(AgentTurns.change(from: basis, to: projectB, id: "b", label: "B", undoName: "Cut")?.patch)
        var multiChange = AgentChange(id: "t1-c1", label: "Hook", undoName: "Agent edit", state: .applied, patch: patchA,
                                      review: .needsYou, version: 1,
                                      alternates: [.init(id: "A", label: "Hook A", patch: patchA),
                                                   .init(id: "B", label: "Hook B", patch: patchB)],
                                      chosenAlternate: "A")
        multiChange.clipId = clipID
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Two hooks"),
                             connector: "fixture", model: "fixture", state: .pending, changes: [multiChange])
        let proposed = try AgentTurns.record(turn, in: projectA, threadId: "fixture")
        await app.shell.attachForTesting(VoxClipDocument(project: proposed, demo: true), selection: .clip(clipID), preview: DemoPreviewEngine())
        let controller = MainWindowController(shell: app.shell)
        defer { controller.window?.close(); app.shell.editor?.close() }
        let editor = try #require(app.shell.editor)
        let delegate = AppDelegate(model: app)
        delegate.commandWindowForTesting = controller.window
        let chat = editor.agentChat
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)

        func tabEvent(shift: Bool = false, repeating: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [],
                                          timestamp: 0, windowNumber: 0, context: nil,
                                          characters: shift ? "\u{19}" : "\t", charactersIgnoringModifiers: "\t",
                                          isARepeat: repeating, keyCode: 48))
        }

        // Focus on a non-text control outside the card (e.g. Viewer's Play button): Tab must not hijack focus traversal.
        let playButton = NSButton(title: "Play", target: nil, action: nil)
        controller.window?.contentView?.addSubview(playButton)
        controller.window?.makeFirstResponder(playButton)
        #expect(!delegate.handleCompareKey(try tabEvent()))
        #expect(chat.activeAlternateID(for: row) == "A")
        #expect(!delegate.handleCompareKey(try tabEvent(repeating: true)))
        #expect(!delegate.handleCompareKey(try tabEvent(shift: true)))
        #expect(chat.activeAlternateID(for: row) == "A")

        // #114 B2: focus inside the open card's own AppKit host in the real window. Plain Tab cycles versions, Shift-Tab
        // stays ordinary focus traversal. (SwiftUI keyboard focus needs Full Keyboard Access, so the responder here is an
        // AppKit control placed in the card's host; with it on, SwiftUI's focused control lives in that same host.)
        let window = try #require(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let cardHost = try #require(window.contentView.map(views)?.first { $0.identifier == ChangeCardHost.identifier })
        let cardButton = NSButton(title: "Keep A", target: nil, action: nil)
        cardHost.addSubview(cardButton)
        #expect(window.makeFirstResponder(cardButton))
        #expect(window.firstResponder === cardButton)
        #expect(delegate.handleCompareKey(try tabEvent()))
        #expect(chat.activeAlternateID(for: row) == "B")
        #expect(delegate.handleCompareKey(try tabEvent(repeating: true)))
        #expect(chat.activeAlternateID(for: row) == "B")
        #expect(!delegate.handleCompareKey(try tabEvent(shift: true)))
        #expect(chat.activeAlternateID(for: row) == "B")

        // Moving focus back to the viewer control restores ordinary Tab traversal.
        controller.window?.makeFirstResponder(playButton)
        #expect(!delegate.handleCompareKey(try tabEvent()))
        #expect(chat.activeAlternateID(for: row) == "B")

        // Back inside the card, Tab cycles again.
        #expect(window.makeFirstResponder(cardButton))
        #expect(delegate.handleCompareKey(try tabEvent()))
        #expect(chat.activeAlternateID(for: row) == "A")
        #expect(!delegate.handleCompareKey(try tabEvent(shift: true)))

        // On a single-version card, Tab is never taken even with focus inside the card or held.
        chat.keepChangeCard(row)
        let keptRow = try #require(chat.doneReviewRows.first)
        chat.openReviewRow(keptRow)
        controller.window?.makeFirstResponder(cardButton)
        #expect(!delegate.handleCompareKey(try tabEvent()))
        #expect(!delegate.handleCompareKey(try tabEvent(repeating: true)))
        #expect(!delegate.handleCompareKey(try tabEvent(shift: true)))
    }
    #endif

    /// #114 A6: each version shows only its own check reason; a clean alternate never inherits the applied version's warning.
    @Test func cleanAlternateShowsNoWarningFromFlaggedAppliedVersion() throws {
        let editor = try open()
        defer { editor.close() }
        let basis = editor.project
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = editor.words
        try #require(words.count >= 4)

        var projectA = basis
        projectA.edits.cutWordIds = [words[0].id]
        var projectB = basis
        projectB.edits.cutWordIds = [words[1].id]
        var projectC = basis
        projectC.edits.cutWordIds = [words[2].id]
        let patchA = try #require(AgentTurns.change(from: basis, to: projectA, id: "a", label: "A", undoName: "Cut")?.patch)
        let patchB = try #require(AgentTurns.change(from: basis, to: projectB, id: "b", label: "B", undoName: "Cut")?.patch)
        let patchC = try #require(AgentTurns.change(from: basis, to: projectC, id: "c", label: "C", undoName: "Cut")?.patch)

        var change = AgentChange(id: "t1-c1", label: "Hook", undoName: "Agent edit", state: .applied, patch: patchA,
                                 check: "Ends mid-breath.", review: .needsYou, version: 1,
                                 alternates: [.init(id: "A", label: "Flagged A", patch: patchA, check: "Ends mid-breath."),
                                              .init(id: "B", label: "Clean B", patch: patchB, check: nil),
                                              .init(id: "C", label: "Own check C", patch: patchC, check: "Slightly rushed.")],
                                 chosenAlternate: "A")
        change.clipId = clipID
        let turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Three hooks"),
                             connector: "fixture", model: "fixture", state: .pending, changes: [change])
        let proposed = try AgentTurns.record(turn, in: projectA, threadId: "fixture")
        editor.replace(proposed, name: "Chat proposal", fromAgentChat: true)

        let chat = editor.agentChat
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)

        #expect(chat.cardCheckReason(for: row) == "Ends mid-breath.")
        chat.selectChangeAlternate(row, id: "B")
        #expect(chat.cardCheckReason(for: row) == nil)
        chat.selectChangeAlternate(row, id: "C")
        #expect(chat.cardCheckReason(for: row) == "Slightly rushed.")

        let host = NSHostingView(rootView: AgentEditCard(chat: chat, row: row).frame(width: 560))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)

        // A single-version card still shows its own row check reason.
        chat.selectChangeAlternate(row, id: "A")
        chat.keepChangeCard(row)
        let single = try #require(chat.doneReviewRows.first)
        #expect(chat.cardCheckReason(for: single) == "Ends mid-breath.")
    }

    /// #114 A8: reopening the same card resets any temporary alternate or Before preview back to the applied version.
    @Test func reopeningSameCardResetsTemporaryPreviewToAppliedVersion() throws {
        let editor = try open()
        defer { editor.close() }
        let basis = editor.project
        let clipID = try #require(basis.edits.clips.first?.id)
        let words = editor.words
        try #require(words.count >= 3)

        var projectA = basis
        projectA.edits.cutWordIds = [words[0].id]
        var projectB = basis
        projectB.edits.cutWordIds = [words[1].id]
        let patchA = try #require(AgentTurns.change(from: basis, to: projectA, id: "a", label: "A", undoName: "Cut")?.patch)
        let patchB = try #require(AgentTurns.change(from: basis, to: projectB, id: "b", label: "B", undoName: "Cut")?.patch)

        var claudeChange = AgentChange(id: "t1-c1", label: "Hook", undoName: "Agent edit", state: .applied, patch: patchA,
                                       review: .kept, version: 1,
                                       alternates: [.init(id: "A", label: "First hook", patch: patchA),
                                                    .init(id: "B", label: "Second hook", patch: patchB)],
                                       chosenAlternate: "A")
        claudeChange.clipId = clipID
        var turn = AgentTurn(id: "t1", kind: .agent, createdAt: Date(), request: .init(text: "Pick a hook"),
                             connector: "fixture", model: "fixture", state: .kept, changes: [claudeChange])
        turn.wasKept = true
        let saved = try AgentTurns.record(turn, in: projectA, threadId: "fixture")
        editor.replace(saved, name: "Claude pick", fromAgentChat: true)

        let chat = editor.agentChat
        let doneRow = try #require(chat.doneReviewRows.first)
        chat.openReviewRow(doneRow)
        chat.selectChangeAlternate(doneRow, id: "B")
        #expect(chat.activeAlternateID(for: doneRow) == "B")
        #expect(editor.changePreviewCursor == doneRow.cursor)
        #expect(editor.changePreviewAlternateID == "B")

        // Reopening the same Done row resets both the visible version and the preview back to applied A.
        chat.openReviewRow(doneRow)
        #expect(chat.activeAlternateID(for: doneRow) == "A")
        #expect(editor.changePreviewCursor == nil)
        #expect(editor.changePreviewAlternateID == nil)
        #expect(editor.agentPreviewMode == .proposed)

        // Reopening after toggling Before also restores applied A.
        #expect(chat.handleChangeKey("\\"))
        #expect(editor.agentPreviewMode == .before)
        chat.openReviewRow(doneRow)
        #expect(editor.changePreviewCursor == nil)
        #expect(editor.agentPreviewMode == .proposed)
    }

    #if DEBUG
    /// A reload drops a quoted refusal only when this project brings that same request back.
    @Test func aReloadDropsARefusedRowOnlyForTheSameProjectAndRequest() throws {
        let editor = try open()
        defer { editor.close() }
        let chat = editor.agentChat
        var project = editor.project
        let aim = AgentAim.clip(editor.renderedActiveClipID)
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [
            AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 1_795_790_000),
                      request: .init(text: "Request A", aim: aim), connector: "fixture", model: "fixture", state: .queued),
        ])
        #expect(editor.replace(project, name: "Queue a row") != nil)
        chat.quoteForTesting([
            .init(request: .init(text: "Request A", aim: aim), reason: AgentChatSession.stoppedBeforeSentReason,
                  key: "other", sequence: 1, sourceTurnID: "t1", sourceProjectID: "other-project"),
            .init(request: .init(text: "Request A", aim: aim), reason: AgentChatSession.stoppedBeforeSentReason,
                  key: "same", sequence: 2, sourceTurnID: "t1", sourceProjectID: editor.project.id),
        ])
        chat.resetOnReload()
        #expect(chat.quote.map(\.key) == ["other"])
    }

    /// KK7: a stopped row Undo Locate dropped, and a queued row the session has since stopped, both stay in the thread.
    @Test func mergeChatRowsPutsBackAStoppedTurnUndoLocateDropped() throws {
        let editor = try open()
        defer { editor.close() }
        let when = Date(timeIntervalSince1970: 1_795_790_000)
        let aim = AgentAim.clip(editor.renderedActiveClipID)
        let earlier = AgentTurn(id: "earlier", createdAt: when, request: .init(text: "Earlier line", aim: aim),
                                connector: "fixture", model: "fixture", state: .kept)
        let receipt = AgentTurn.Event(kind: .bought, undoName: "Look $1", target: "Look", at: when)
        let stopped = AgentTurn(id: "held", createdAt: when.addingTimeInterval(1), request: .init(text: "Brighten the open", aim: aim),
                                connector: "fixture", model: "fixture", state: .stopped, events: [receipt])
        let queued = AgentTurn(id: "waiting", createdAt: when.addingTimeInterval(2), request: .init(text: "Then trim", aim: aim),
                               connector: "fixture", model: "fixture", state: .queued)
        var base = editor.project
        base.agentThread = AgentThread(id: "thread", turns: [earlier, queued])
        #expect(editor.replace(base, name: "Seed the thread") != nil)
        var candidate = base
        var stoppedQueued = queued
        stoppedQueued.state = .stopped
        candidate.agentThread = AgentThread(id: "thread", turns: [earlier, stopped, stoppedQueued])
        #expect(editor.mergeChatRows(of: candidate, name: "Chat proposal"))
        let turns = try #require(editor.project.agentThread?.turns)
        #expect(turns.map(\.id) == ["earlier", "held", "waiting"])
        #expect(turns.map(\.state) == [.kept, .stopped, .stopped])
        #expect(turns.first { $0.id == "held" }?.events == [receipt])
        #expect(turns.filter { $0.events.contains(receipt) }.count == 1)

        var empty = editor.project
        empty.agentThread = nil
        #expect(editor.replace(empty, name: "Drop the thread") != nil)
        var onlyStopped = empty
        onlyStopped.agentThread = AgentThread(id: "thread", mode: .propose, turns: [stopped])
        #expect(editor.mergeChatRows(of: onlyStopped, name: "Chat proposal"))
        #expect(editor.project.agentThread?.turns.map(\.id) == ["held"])
        #expect(editor.project.agentThread?.turns.first?.state == .stopped)
    }
    #endif
}

/// #114's single-question names, read through r16's per-question cards (#112). Each test that uses them asks one question at
/// a time.
@MainActor extension AgentChatViewModel {
    fileprivate func question(for turn: AgentTurn) -> AgentChatSession.Question? { questionCard(for: turn)?.question }
    fileprivate func questionReason(for turn: AgentTurn) -> String? {
        guard let card = questionCard(for: turn) else { return "A later request came after this question." }
        return questionReason(for: card)
    }
    /// The question the inbox offers: the first answerable card's.
    fileprivate var reviewQuestion: AgentChatSession.Question? { answerableQuestions.first?.question }
    /// A card's answer, on the one open question.
    fileprivate func answer(_ text: String) async {
        guard let card = openQuestions.first else { return }
        _ = await answer(text, to: card.turn)
    }
    /// #114's one-line quote: the not-sent notice over every quoted request.
    fileprivate var quoteNotice: String? { quote.isEmpty ? nil : AgentChatSession.notSentNotice(quote.map(\.request.text)) }
}
