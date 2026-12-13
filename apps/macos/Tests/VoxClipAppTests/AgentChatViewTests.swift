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
        // As after Ask again on a turn whose mark is on another clip: the message waits behind the running turn.
        chat.aim = try #require(AgentAim.mark(other.id, seconds: 1, shape: .box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)), project: editor.project))
        await chat.send("Blur this.")
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        release.yield(())
        await sending.value
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.images.isEmpty == true)
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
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
                      recording: URL? = nil, savedThread: AgentThread? = nil) throws -> EditorModel {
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
        if let savedThread { project.agentThread = savedThread }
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
        chat.sessionForTesting?.onUnsent?([.init(order: 99, request: .init(text: "Make it shorter."))])
        let quoted: String? = AgentChatSession.notSentNotice(["Make it shorter."])
        #else
        let quoted: String? = nil
        #endif
        #expect(chat.notice == AgentChatViewModel.pictureUnavailableNotice)
        #expect(chat.quote == quoted)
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
            #expect(chat.quote == quoted)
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
        #expect(chat.quote == quoted)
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
        let connector = ScriptedConnector(id: .anthropic, replies: [reply([]), reply([])])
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
        await chat.send("First approved request")
        guard case .approvalRequired(let nextApproval) = chat.status else { Issue.record("Declining must not approve the key"); return }
        await chat.respond(nextApproval, allow: true)
        #expect(chat.skillDraftReason(for: finished) == nil)
        await chat.send("Second approved request")
        #expect(await connector.requests.count == 2)
        #expect(chat.turns.map(\.request.text) == ["First approved request", "Second approved request"])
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
        #expect(chat.liveTurnID == nil)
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
        #expect(chat.revisingChange == row.cursor)
        release.yield()
        await revising.value

        let clip = try #require(editor.project.edits.clips.first?.id)
        await hold.arm()
        let tidying = Task { await chat.send("Tidy the ending.", aim: .clip(clip)) }
        _ = await checking.next()
        #expect(chat.isRunning)
        #expect(chat.revisingChange == nil)
        release.yield()
        await tidying.value
    }

    /// Holds the next status check once it is armed.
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
        #expect(chat.questionReason(for: asked) == "A later request came after this question.")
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
        let reused = try #require(chat.turns.last)
        #expect(reused.id == asked.id)
        #expect(await connector.requests.last?.instruction.contains("You asked:") == false)
        #expect(chat.question(for: reused) == nil)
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
    /// nor counts it, and its card says why.
    @Test func anAnswerWaitingForApprovalTakesTheQuestionOutOfTheInbox() async throws {
        let connector = ScriptedConnector(replies: [Self.openingQuestion, Self.doneReply])
        let editor = try open(connector)
        defer { editor.close() }
        let chat = editor.agentChat
        await chat.send("Tighten the opening.")
        guard case .question = chat.status else { Issue.record("Expected a question"); return }
        let asked = try #require(chat.turns.last)
        #expect(chat.needsYouCount == chat.waitingReviewRows.count + 1)
        await connector.setSignIn("api_key")
        await chat.answer("Yes")
        guard case .approvalRequired = chat.status else { Issue.record("Expected the approval, got \(chat.status)"); return }
        #expect(chat.reviewQuestion == nil)
        #expect(chat.needsYouCount == chat.waitingReviewRows.count)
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
        let asks: (String) -> Bool = { $0.hasSuffix(" asks: Open on the result?") }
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
        #expect(chat.setUpReason == "Stop the running turn to switch the AI.")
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

    /// #114 W2: Stop while an answer is checked, with a message queued behind it, quotes that message back and leaves
    /// nothing waiting: the card answers again, and its answer carries the question.
    @Test func aStoppedAnswerLeavesTheCardAnswerable() async throws {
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
        guard case .question = chat.status else { Issue.record("Expected a question, got \(chat.status)"); return }
        let asked = try #require(chat.turns.last)
        let answering = Task { await chat.answer("Yes") }
        for await _ in checking { break }
        await chat.send("Make it shorter.")
        chat.stop()
        finishCheck.yield(())
        finishCheck.finish()
        await answering.value
        #expect(chat.quote == AgentChatSession.notSentNotice(["Make it shorter."]))
        #expect(chat.questionReason(for: asked) == nil)
        #expect(chat.reviewQuestion?.text == "Open on the result?")

        await chat.answer("No")
        let requests = await connector.requests
        #expect(requests.count == 2)
        #expect(requests.last?.instruction.contains("You asked: “Open on the result?” My answer: No") == true)
        #expect(requests.contains { $0.instruction.contains("Make it shorter.") } == false)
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
        #expect(editor.announcements.contains { $0.contains(" asks: ") } == false)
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
        #expect(editor.announcements.contains { $0.hasSuffix(" asks: Open on the result?") } == false)
        return editor
    }

    /// #114 A2: a question its connector kept from answering is said once when a connector check finds it ready again.
    @Test func aQuestionIsAnnouncedWhenItsConnectorIsReadyAgain() async throws {
        let editor = try await questionBehindAnUnavailableCheck()
        defer { editor.close() }
        let chat = editor.agentChat
        let provider = try #require(chat.provider)
        chat.applyConnectorStatus(.ready, for: provider)
        #expect(chat.reviewQuestion?.text == "Open on the result?")
        chat.applyConnectorStatus(.ready, for: provider)
        #expect(editor.announcements.filter { $0.hasSuffix(" asks: Open on the result?") }.count == 1)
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
        #expect(editor.announcements.filter { $0.hasSuffix(" asks: Open on the result?") }.count == 1)
    }
    #endif

    /// #114 A4: the quote of a message queued behind a stopped chip outlasts the chip's own send.
    @Test func aQuoteOutlastsTheStoppedChipSend() async throws {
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
        #expect(chat.quote == AgentChatSession.notSentNotice(["Make it shorter."]))
        #expect(chat.turns.isEmpty)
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

    /// Sends `text` while a chip waits in its check, then stops: the chip's request is dropped and `text` is quoted (#114 A4).
    private func quoteBehindAChip(_ chat: AgentChatViewModel, gate: CheckGate, text: String) async throws {
        let round = gate.arm()
        let chip = try #require(chat.chips.first { $0.id == "shape-showreel" })
        let using = Task { await chat.useChip(chip) }
        for await _ in round.entered { break }
        await chat.send(text)
        chat.stop()
        round.release.yield(())
        await using.value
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
        try await quoteBehindAChip(chat, gate: gate, text: "Make it shorter.")
        await chat.send("Make two clips.")
        let turn = try #require(chat.turns.last)
        #expect(turn.state == .pending)
        chat.undo("t-missing")
        #expect(chat.notice != nil)
        chat.keep(turn.id)
        #expect(chat.turns.last?.state == .kept)
        #expect(chat.notice == nil)
        #expect(chat.quote == AgentChatSession.notSentNotice(["Make it shorter."]))
        chat.dismissQuote()
        #expect(chat.quote == nil)
    }

    /// #114 XT2: a missing-words notice under the quote clears when the creator picks new words, and the quote stays.
    @Test func aMissingWordsNoticeUnderTheQuoteClearsWhenNewWordsArePicked() async throws {
        let gate = CheckGate()
        let editor = try open(ScriptedConnector(script: [], availability: { await gate.check() }))
        defer { editor.close() }
        let chat = editor.agentChat
        try await quoteBehindAChip(chat, gate: gate, text: "Make it shorter.")
        chat.aim = try #require(editor.chatWordAim(["w12"]))
        var next = editor.project
        next.transcript?.words.removeAll { $0.id == "w12" }
        _ = try #require(editor.replace(next, name: "Remove the word"))
        #expect(chat.notice == "The words you pointed at are gone. Aiming at the clip.")
        chat.aim = try #require(editor.chatWordAim(["w13"]))
        #expect(chat.notice == nil)
        #expect(chat.quote == AgentChatSession.notSentNotice(["Make it shorter."]))
    }

    /// #114 C5: two requests that weren't sent are both quoted, even when they say the same thing.
    @Test func twoUnsentRequestsWithTheSameWordsAreBothQuoted() async throws {
        let gate = CheckGate()
        let editor = try open(ScriptedConnector(script: [], availability: { await gate.check() }))
        defer { editor.close() }
        let chat = editor.agentChat
        try await quoteBehindAChip(chat, gate: gate, text: "Shorten this.")
        try await quoteBehindAChip(chat, gate: gate, text: "Shorten this.")
        #expect(chat.quote == AgentChatSession.notSentNotice(["Shorten this.", "Shorten this."]))
        #expect(chat.turns.isEmpty)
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
        #expect(chat.revisingChange == row.cursor)
        let clip = try #require(editor.project.edits.clips.first?.id)
        await chat.send("Tidy the ending.", aim: .clip(clip))
        await hold.arm()
        release.yield()
        var checking = checks.makeAsyncIterator()
        _ = await checking.next()
        #expect(chat.isRunning)
        #expect(chat.revisingChange == nil)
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

        let stage = CGSize(width: WorkspaceLayout.rightRange.lowerBound, height: ShellMetrics.timelineWithCard)
        let panel = NSHostingView(rootView: TimelinePanel(model: editor, shell: app.shell).frame(width: stage.width, height: stage.height))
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
        let canvas = try #require(views(panel).first { $0 is TimelineCanvasView })
        #expect(canvas.convert(canvas.bounds, to: nil).intersection(panel.convert(panel.bounds, to: nil)).height > 0)

        // The card stays inside the pane's height and scrolls its body. (The timeline toolbar is wider than this Stage and
        // shifts every row sideways alike; that isn't the card's doing.)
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

        let stage = CGSize(width: WorkspaceLayout.rightRange.lowerBound, height: ShellMetrics.timelineWithCard)
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        var windows: [NSWindow] = []
        defer { windows.forEach { $0.close() } }
        /// The card as the minimum Stage lays it out now: its host, its scrolling body and the views pinned outside it.
        func render() throws -> (host: NSView, scroll: NSScrollView, pinned: [NSView], fits: Bool) {
            let panel = NSHostingView(rootView: TimelinePanel(model: editor, shell: app.shell).frame(width: stage.width, height: stage.height))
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
        chat.openReviewRow(row)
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
}
