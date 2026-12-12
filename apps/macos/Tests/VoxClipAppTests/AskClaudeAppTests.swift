#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
import CoreImage
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// ✦ Ask Claude entry points, timeline FX controls, and viewer adjust box geometry (design.md §6.8).
/// All ✦ Ask Claude entries focus Agent Chat and set its aim; the legacy panel is retired.
@Suite("Ask Claude", .serialized, .offlineFixtures)
@MainActor struct AskClaudeAppTests {
    private func open(project seed: Project? = nil, selection: SidebarItem = .fullTake) async throws -> (WorkspaceShell, EditorModel, UndoManager) {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        app.loadCatalogue()
        app.set("llm.connector", .string("claude-code"))
        var project: Project
        if let seed { project = seed }
        else {
            let shared = try SharedResources.locate()
            let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
            project = try DebugExplorer.fiveQuestions(from: base)
        }
        project.id = "0d6f3a52-8a59-4c0e-9d1b-2f8e7c4a6b31"
        let shell = WorkspaceShell(app: app)
        await shell.attachForTesting(VoxClipDocument(project: project, demo: true), selection: selection)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        let undo = UndoManager(); undo.groupsByEvent = false; editor.undoManager = undo
        return (shell, editor, undo)
    }

    private func select(_ editor: EditorModel, _ range: ClosedRange<Int>) {
        editor.selectedWordIDs = Set(editor.words[range].map(\.id))
    }

    private func aimProject() throws -> Project {
        let file = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/replays/aim-range.json")
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return try JSONProjectStore.decode(JSONSerialization.data(withJSONObject: #require(fixture?["project"])))
    }

    @Test func askClaudeKeepsAnExactStoryTranscriptSelection() async throws {
        var project = try aimProject()
        let clip = ClipRange(id: "story-aim", startWordId: "w1", endWordId: "w4", parts: [
            .init(id: "first", startWordId: "w1", endWordId: "w1"),
            .init(id: "second", startWordId: "w3", endWordId: "w4")
        ])
        project.edits.clips.append(clip)
        let (shell, editor, _) = try await open(project: project, selection: .clip(clip.id))
        defer { editor.close() }
        editor.selectedWordIDs = ["w1", "w3"]
        editor.openAskClaudeOnSelection()
        #expect(shell.editor?.agentChat.currentAim.wordIds == ["w1", "w3"])
    }

    @Test func removingTheAimedWordsReturnsTheComposerToTheClip() async throws {
        let (_, editor, _) = try await open(project: aimProject(), selection: .clip("clip-aim"))
        defer { editor.close() }
        let chat = editor.agentChat
        chat.aim = try #require(editor.chatWordAim(["w2"]))
        var next = editor.project
        next.transcript?.words.removeAll { $0.id == "w2" }
        _ = try #require(editor.replace(next, name: "Remove the word"))
        #expect(chat.currentAim == .clip("clip-aim"))
        #expect(chat.notice == "The words you pointed at are gone. Aiming at the clip.")
    }

    @Test func trimmingPastTheMarkedFrameReturnsTheComposerToTheClip() async throws {
        let (_, editor, _) = try await open(project: aimProject(), selection: .clip("clip-aim"))
        defer { editor.close() }
        let chat = editor.agentChat
        let shape = FrameMark.box(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        chat.aim = try #require(AgentAim.mark("clip-aim", seconds: 0.5, shape: shape, project: editor.project))
        var next = editor.project
        let index = try #require(next.edits.clips.firstIndex { $0.id == "clip-aim" })
        next.edits.clips[index].startWordId = "w2"
        _ = try #require(editor.replace(next, name: "Trim the start"))
        #expect(chat.currentAim == .clip("clip-aim"))
        #expect(chat.notice == "The marked frame was cut. Mark it again.")
    }

    @Test func crossRecordingWordsKeepAskClaudeVisibleWithAReason() async throws {
        let file = try SharedResources.locate().root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")
        let project = try JSONProjectStore.decode(Data(contentsOf: file))
        let (_, editor, _) = try await open(project: project)
        defer { editor.close() }
        editor.selectedWordIDs = ["w2", "r2.w1"]
        let focus = editor.agentChat.focusRevision
        #expect(editor.askClaudeWordSelection != nil)
        #expect(editor.timelineAskClaudeReason == "Select words from one recording")
        editor.openAskClaudeOnSelection()
        #expect(editor.agentChat.focusRevision == focus)
    }

    @Test func askAgainRestoresTheSavedAimWithoutOldAttachments() async throws {
        let (shell, editor, _) = try await open(project: aimProject(), selection: .clip("clip-aim"))
        defer { editor.close() }
        let chat = editor.agentChat
        let current = AgentTurn.Context(kind: .panel, panel: "captions")
        chat.attach(current)
        let words = try #require(editor.chatWordAim(["w2"]))
        let aims: [AgentAim] = [.range("clip-aim", start: 42, end: 51), words, .moment("clip-aim", seconds: 47), .change("t1", change: "t1-c1")]
        for aim in aims {
            chat.aim = nil
            let focus = chat.focusRevision
            let turn = AgentTurn(id: "t1", createdAt: Date(timeIntervalSince1970: 0),
                                 request: .init(text: "Edit this", context: [.init(kind: .clip, clipId: "clip-aim")], aim: aim),
                                 connector: "claude-code", model: "fixture")
            chat.askAgain(for: turn, in: shell)
            #expect(chat.currentAim == aim)
            #expect(chat.attachments == [current])
            #expect(chat.focusRevision == focus + 1)
        }
    }

    @Test func doubleClickOpensTheTimelineEffectAdjustRow() async throws {
        let (shell, editor, undo) = try await open()
        defer { editor.close() }
        let start = editor.words[2].start, end = editor.words[8].end
        let title = ClipEffect(id: "fx-title-1", clipId: nil, kind: .title, start: start, end: end, text: "Day 2", position: .top)
        undo.beginUndoGrouping()
        editor.replace(try ClipEffects.adding([title], to: editor.project), name: "Add title")
        undo.endUndoGrouping()
        let effect = try #require(editor.project.clipEffects.first)
        // A collapsed lane takes no clicks (issue #136), so Titles is open here.
        editor.timelineAllTracks = true
        let canvas = TimelineCanvasView(model: editor, shell: shell)
        defer { canvas.tearDown() }
        let fragment = try #require(canvas.itemFragments.first { $0.display.item.id == .effect(effect.id) })
        let location = canvas.convert(NSPoint(x: fragment.rect.midX, y: fragment.rect.midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
        let steps = editor.undoSteps
        canvas.mouseDown(with: click)
        #expect(editor.timelineEffectsOpen && editor.timelineEffectID == effect.id)
        #expect(editor.undoSteps == steps)
    }

    @Test func aTimelineRangeAndAClipRowOpenChatWithContext() async throws {
        let (shell, editor, _) = try await open()
        defer { editor.close() }
        let words = editor.words
        editor.askClaudeTimeRange = words[1].start...words[6].end
        editor.openAskClaudeOnTimeRange()
        #expect(editor.agentChat.currentAim.kind == .range)
        #expect(editor.agentChat.placeholder == "Ask about this range…")
        #expect(editor.agentChat.focusRevision == 1)
        let clip = try #require(editor.project.edits.clips.first)
        shell.choose(.clip(clip.id), byClick: false)
        editor.openAskClaude(clip: clip.id)
        #expect(editor.agentChat.currentAim == .clip(clip.id))
        #expect(editor.agentChat.focusRevision == 2)
        #expect(!PanelJob.allCases.map(\.rawValue).contains("askClaude"))
    }

    @Test func aTimelineDragThatSelectsOnlyAPauseAsksAboutItsTime() async throws {
        let (_, editor, _) = try await open()
        defer { editor.close() }
        let pause = try #require(editor.pauses.first { $0.end - $0.start >= 0.1 })
        // What a drag with Snapping on leaves inside a pause: the pause, no words.
        editor.selectedWordIDs = []; editor.selectedPauseIDs = [pause.id]
        #expect(editor.timelineRange == nil && editor.askClaudeWordSelection == nil)
        #expect(editor.timelineAskClaudeTimeRange == pause.start...pause.end && editor.timelineAskClaudeReason == nil)
        editor.askClaudeOnTimelineRange()
        #expect(editor.agentChat.currentAim == editor.chatRangeAim(pause.start...pause.end, clipID: editor.activeClip?.id))
        // Words are asked about as words, not as time.
        select(editor, 2...5)
        #expect(editor.timelineAskClaudeTimeRange == nil && editor.timelineAskClaudeReason == nil)
    }

    @Test func missingAIStillFocusesChatWithContextAndShowsItsGate() async throws {
        let (_, editor, _) = try await open()
        defer { editor.close() }
        editor.app.set("llm.connector", .string(""))
        select(editor, 2...5)
        #expect(editor.canAskClaude)
        #expect(editor.agentChat.placeholder == "Say this more simply…")
        editor.openAskClaudeOnSelection()
        #expect(editor.agentChat.attachments.isEmpty)
        #expect(editor.agentChat.focusRevision == 1)
        #expect(editor.agentChat.disabledReason != nil)
        // Read-only projects also route ✦ Ask Claude to Chat so the inline read-only gate shows.
        editor.mediaResolved = false
        #expect(!editor.capabilities.edit && editor.canAskClaude)
        editor.openAskClaudeOnSelection()
        #expect(editor.agentChat.focusRevision == 2)
    }

    @Test func pauseAndTimelineTimeInsertionPreserveAnExplicitAim() async throws {
        let (_, editor, _) = try await open()
        defer { editor.close() }
        let chat = editor.agentChat
        editor.isPlaying = true; editor.isPlaying = false
        #expect(chat.currentAim.kind == .moment)
        select(editor, 2...5)
        let words = chat.currentAim
        editor.isPlaying = true; editor.isPlaying = false
        #expect(chat.currentAim == words)
        chat.draft = "at  please"
        chat.draftSelection = NSRange(location: 3, length: 0)
        chat.insertTimelineTime(47.8)
        #expect(chat.draft == "at 0:47 please")
        #expect(chat.currentAim == words)
        chat.aim = nil
        #expect(chat.currentAim.kind == .clip)
    }

    @Test func mainWindowRedoPreservesTranscriptDocumentRedoAndFieldEditorRedo() async throws {
        let (shell, editor, _) = try await open()
        defer { editor.close() }
        let controller = MainWindowController(shell: shell)
        let window = try #require(controller.window as? MainWindow)
        defer { window.close() }
        let docUndo = try #require(window.undoManager)
        docUndo.groupsByEvent = false
        editor.undoManager = docUndo
        // Focus non-editable TranscriptNSTextView: redo: must bubble to MainWindow and preserve normal document Redo.
        let transcript = TranscriptNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        transcript.isEditable = false
        transcript.allowsUndo = false
        transcript.model = editor
        window.contentView?.addSubview(transcript)
        #expect(window.makeFirstResponder(transcript))
        #expect(transcript.undoManager == nil)
        #expect(!transcript.responds(to: #selector(MainWindow.redo(_:))))
        let item = NSMenuItem(title: "Redo Effects", action: #selector(MainWindow.redo(_:)), keyEquivalent: "Z")
        #expect(!window.validateUserInterfaceItem(item) && item.title == "Redo")
        // Register a normal document edit, undo it, and confirm Edit > Redo restores it while TranscriptNSTextView is focused.
        let title = ClipEffect(id: "fx-redo-1", clipId: nil, kind: .title, start: editor.words[2].start, end: editor.words[5].end, text: "Test", position: .top)
        docUndo.beginUndoGrouping()
        editor.replace(try ClipEffects.adding([title], to: editor.project), name: "Add title")
        docUndo.endUndoGrouping()
        docUndo.undo()
        #expect(editor.project.clipEffects.isEmpty)
        #expect(window.validateUserInterfaceItem(item) && item.title == "Redo Add title")
        window.redo(nil)
        #expect(editor.project.clipEffects.count == 1)
        // With a field editor that has its own UndoManager, field-editor Redo takes precedence over document Redo.
        final class FieldEditorTextView: NSTextView {
            let localUndo = UndoManager()
            override var undoManager: UndoManager? { localUndo }
        }
        let field = FieldEditorTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        var fieldRestored = false
        field.localUndo.groupsByEvent = false
        field.localUndo.beginUndoGrouping()
        field.localUndo.registerUndo(withTarget: field) { _ in
            field.localUndo.registerUndo(withTarget: field) { _ in fieldRestored = true }
        }
        field.localUndo.setActionName("Typing")
        field.localUndo.endUndoGrouping()
        field.localUndo.undo()
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(window.validateUserInterfaceItem(item) && item.title == "Redo Typing")
        window.redo(nil)
        #expect(fieldRestored)
    }

    /// Adjust on a flipped or turned clip (design.md §6.8, §6.9): the viewer's box maps through the clip's flip and quarter
    /// turns, so it sits where the render draws the blur, and a drag maps back to the rect as filmed, which is what is
    /// stored. Dragging the box by a distance moves the drawn box by exactly that distance.
    @Test(arguments: [(true, 0), (true, 90), (false, 270)])
    func theAdjustBoxFollowsAFlippedOrTurnedClipBothWays(flip: Bool, degrees: Int) throws {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        project.export.aspect = .landscape
        project = try ClipControlsProject.setting(ProjectClipControls(clipId: "clip-main", flipHorizontal: flip, rotationDegrees: degrees), in: project)
        #expect(project.edits.activeClipId == "clip-main")
        let stage = CGSize(width: 320, height: 180)
        let filmed = ClipEffect.Rect(x: 0.3, y: 0.35, width: 0.1, height: 0.1)
        let controls = try #require(ClipControlsProject.controls(for: "clip-main", in: project))
        let shown = controls.mapRect(filmed)
        let scale = AskClaudeRectOverlay.pictureScale(project: project, stage: stage)
        let frame = try #require(AskClaudeRectOverlay.frame(filmed, project: project, stage: stage))
        // Where the render draws it: the flipped and turned rect through the centred crop.
        #expect(abs(frame.midX - (stage.width / 2 + (shown.midX - 0.5) * scale.width)) < 1e-6)
        #expect(abs(frame.midY - (stage.height / 2 + (shown.midY - 0.5) * scale.height)) < 1e-6)
        if flip, degrees == 0 { #expect(abs(frame.midX - (160 + 0.15 * 320)) < 1e-6, "mirrored to the right of the centre") }
        // A drag on the stage moves the drawn box by the drag and stores the rect as filmed.
        let drag = CGSize(width: 12, height: -8)
        let moved = AskClaudeRectOverlay.dragged(filmed, by: drag, project: project, stage: stage)
        let after = try #require(AskClaudeRectOverlay.frame(moved, project: project, stage: stage))
        #expect(abs(after.midX - (frame.midX + drag.width)) < 1e-6 && abs(after.midY - (frame.midY + drag.height)) < 1e-6, "\(after) vs \(frame)")
        #expect(abs(moved.width - filmed.width) < 1e-9 && abs(moved.height - filmed.height) < 1e-9)
        // Unflipped, the same drag would have moved the stored rect the other way (or across) on the source.
        let naive = ClipEffect.Rect(x: filmed.x + drag.width / scale.width, y: filmed.y + drag.height / scale.height, width: filmed.width, height: filmed.height)
        #expect(abs(naive.x - moved.x) > 1e-3 || abs(naive.y - moved.y) > 1e-3)
    }

    /// The box Adjust draws on the viewer sits on the blur the render draws (the compositor's own steps: orient, crop,
    /// `EffectFrames.picture`), on a flipped clip and a flipped and turned one.
    @Test(arguments: [(true, 0), (true, 90)])
    func theAdjustBoxSitsOnTheRenderedBlur(flip: Bool, degrees: Int) throws {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        project.export.aspect = .landscape
        let controls = ProjectClipControls(clipId: "clip-main", flipHorizontal: flip, rotationDegrees: degrees)
        project = try ClipControlsProject.setting(controls, in: project)
        let video = try #require(project.media.source.video)
        let output = CGSize(width: 640, height: 360)
        // A fine checkerboard the size of the source as filmed, so the blur changes every pixel it covers.
        let source = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputColor0": CIColor(red: 0.9, green: 0.8, blue: 0.2),
            "inputColor1": CIColor(red: 0.1, green: 0.2, blue: 0.5), "inputWidth": 12, "inputCenter": CIVector(x: 0, y: 0), "inputSharpness": 1])!
            .outputImage!.cropped(to: CGRect(x: 0, y: 0, width: video.width, height: video.height))
        let oriented = ClipPicture.orient(source, controls: controls)
        let crop = FrameCompositor.centerCrop(source: oriented.extent, output: output)
        let plain = CompositionFrameGeometry.fill(oriented, crop: crop, output: output)
        // Off the centre line, so a box drawn unflipped would miss the blur.
        let filmed = ClipEffect.Rect(x: 0.38, y: 0.3, width: 0.1, height: 0.1)
        let blur = ClipEffect(id: "fx-blur-1", clipId: "clip-main", kind: .blur, start: 0, end: 4, rect: filmed,
                              tracking: ClipEffect.Tracking.none, track: [])
        let frames = EffectFrames(input: ClipEffectsRenderInput(effects: [blur], soundURLs: [:]))
        let blurred = frames.picture(plain, source: oriented.extent, crop: crop, output: output, time: 1, controls: controls)
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        let width = Int(output.width), height = Int(output.height)
        func pixels(_ image: CIImage) -> [UInt8] {
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            context.render(image, toBitmap: &rgba, rowBytes: width * 4, bounds: CGRect(origin: .zero, size: output), format: .RGBA8,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return rgba
        }
        let before = pixels(plain), after = pixels(blurred)
        // The changed pixels' bounds, top-left origin like the viewer's stage.
        var changed = CGRect.null
        for row in 0..<height { for column in 0..<width {
            let index = (row * width + column) * 4
            if (0..<3).contains(where: { abs(Int(before[index + $0]) - Int(after[index + $0])) > 8 }) {
                changed = changed.union(CGRect(x: column, y: row, width: 1, height: 1))
            }
        } }
        let box = try #require(AskClaudeRectOverlay.frame(filmed, project: project, stage: output))
        #expect(!changed.isNull)
        #expect(abs(changed.minX - box.minX) <= 2 && abs(changed.maxX - box.maxX) <= 2 && abs(changed.minY - box.minY) <= 2
                && abs(changed.maxY - box.maxY) <= 2, "blur \(changed) vs box \(box)")
        // The picture with the viewer's box on it, for the review.
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let graphics = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        graphics.draw(try #require(context.createCGImage(blurred, from: CGRect(origin: .zero, size: output), format: .RGBA8, colorSpace: space)),
                      in: CGRect(origin: .zero, size: output))
        graphics.setStrokeColor(CGColor(srgbRed: 1, green: 0.82, blue: 0.04, alpha: 1)); graphics.setLineWidth(2); graphics.setLineDash(phase: 0, lengths: [6, 3])
        graphics.stroke(CGRect(x: box.minX, y: output.height - box.maxY, width: box.width, height: box.height).insetBy(dx: 1, dy: 1))
        try ReviewCaptures.write(try #require(graphics.makeImage()), name: degrees == 0 ? "adjust-box-flipped" : "adjust-box-flipped-turned-\(degrees)")
    }
}
#endif
