#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// Checks for F3: playhead ticks must not trigger `TranscriptTextView.updateNSView`, `ViewerSection.body`, a new
/// selection-bar signature, or cut-set symmetric differences, while keeping the caret, current-paragraph gutter marker,
/// selection bar, and AI voice tag working as before. Each change waits, under a deadline, for its observed effect.
@Suite("Playhead tick isolation", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil, "Use an isolated VOXCLIP_DATA_DIR"), .offlineFixtures)
@MainActor struct PlayheadTickIsolationTests {
    private func makeApp() -> AppModel {
        let parent = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("voxclip-playhead-tick-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("Cache"), withIntermediateDirectories: true)
        return AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
    }

    /// Three distinct paragraphs separated by long pauses, with cut words already present.
    private func multiParagraphProject() throws -> Project {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var words: [TimedWord] = []
        var time = 0.2
        for paragraph in 0..<3 {
            for word in 0..<8 {
                let id = "p\(paragraph)w\(word)"
                let text = word == 7 ? "end\(paragraph)." : "word\(paragraph)_\(word)"
                words.append(TimedWord(id: id, text: text, kind: .word, start: time, end: time + 0.35))
                time += 0.40
            }
            time += 2.5
        }
        project.transcript?.words = words
        project.transcript?.durationSeconds = time + 1.0
        project.media.source.durationSeconds = time + 1.0
        project.edits = ProjectEdits(cutWordIds: ["p0w2", "p1w2", "p2w2"])
        return project
    }

    private func hostWindow<Content: View>(_ content: Content, size: CGSize) -> (window: NSWindow, host: NSHostingView<Content>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: content)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    /// Lays the host out until `condition` holds, failing the test after a bounded deadline.
    @discardableResult
    private func until(_ host: NSView, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async -> Bool {
        await TestDeadline.until(timeout: .seconds(30), sourceLocation: sourceLocation) {
            host.layoutSubtreeIfNeeded()
            return condition()
        }
    }

    /// The view under test with a sibling that shows the playhead, in one host: once the sibling shows a tick, SwiftUI has
    /// run the update that tick caused, so a count read then includes anything the tick did to the view under test.
    private struct Probed<Content: View>: View {
        let model: EditorModel
        let content: Content
        let height: CGFloat
        var body: some View {
            VStack(spacing: 0) {
                content.frame(height: height)
                TickProbe(model: model)
            }
        }
    }
    private struct TickProbe: View {
        let model: EditorModel
        var body: some View {
            let shown = Self.text(model.sourceTime)
            Text(shown).columnLayoutEvidence("probe.time", text: shown).frame(height: 20)
        }
        static func text(_ time: Double) -> String { String(format: "%.3f", time) }
    }

    /// Waits until the probe shows `model`'s playhead.
    @discardableResult
    private func ticked(_ host: NSView, _ model: EditorModel, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await until(host, sourceLocation: sourceLocation) { DebugRightColumn.texts(in: host)["probe.time"] == TickProbe.text(model.sourceTime) }
    }

    private func findTranscriptView(in root: NSView) -> TranscriptNSTextView? {
        if let text = root as? TranscriptNSTextView { return text }
        for child in root.subviews {
            if let found = findTranscriptView(in: child) { return found }
        }
        return nil
    }

    /// The selection bar is placed again only when its inputs change: the playhead is not one of them, and real selection
    /// and cut changes are.
    @Test func selectionBarSignatureIgnoresThePlayheadAndFollowsSelectionAndCuts() throws {
        let app = makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let model = EditorModel(document: VoxClipDocument(project: try multiParagraphProject(), demo: true),
                                app: app, preview: DemoPreviewEngine())
        defer { model.close() }
        model.mediaResolved = true
        model.refresh()

        let start = SelectionBarSignature(model: model)
        for word in model.words { model.sourceTime = word.start + 0.05 }
        #expect(SelectionBarSignature(model: model) == start, "playback leaves the signature as it was")

        let word = model.words[1].id
        model.selectedWordIDs = [word]
        let selected = SelectionBarSignature(model: model)
        #expect(selected != start)
        #expect(selected.selectedWords == [word])

        model.apply(.cutSelection(ids: [word]), name: "Cut selection")
        let cut = SelectionBarSignature(model: model)
        #expect(cut != selected)
        #expect(cut.cutWords.contains(word))
        model.sourceTime = model.words[5].start
        #expect(SelectionBarSignature(model: model) == cut)
    }

    @Test(.timeLimit(.minutes(1))) func playheadTicksDoNotTriggerTranscriptUpdateNSViewAndStillMoveCaretAndParagraph() async throws {
        let app = makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let model = EditorModel(document: VoxClipDocument(project: try multiParagraphProject(), demo: true),
                                app: app, preview: DemoPreviewEngine())
        defer { model.close() }
        model.mediaResolved = true
        model.refresh()
        model.sourceTime = model.words[0].start + 0.05

        let (window, host) = hostWindow(Probed(model: model, content: TranscriptTextView(model: model), height: 460), size: CGSize(width: 640, height: 480))
        defer { window.contentView = nil; window.close() }
        try #require(await until(host) { findTranscriptView(in: host)?.renderer?.paragraphs.count ?? 0 >= 3 })
        let text = try #require(findTranscriptView(in: host))
        let renderer = try #require(text.renderer)
        let coordinator = try #require(text.delegate as? TranscriptTextView.Coordinator)
        // The playhead observer starts from a task queued when the view was made.
        try #require(await until(host) { renderer.caretOffset == renderer.caretOffset(atTime: model.sourceTime) })
        let initialParagraph = renderer.currentParagraph
        let initialCaretOffset = renderer.caretOffset
        try #require(await ticked(host, model))

        let updatesBefore = coordinator.updatesForTests
        let barRefreshesBefore = text.selectionBarRefreshesForTests
        renderer.cutSetDiffCountForTests = 0
        let caretMovesBefore = renderer.caretMoves

        // Advance the playhead across words spanning all three paragraphs; each tick waits for the caret to follow and for
        // the update it caused to have run.
        for word in model.words.dropFirst() {
            model.sourceTime = word.start + 0.05
            #expect(await until(host) { renderer.caretOffset == renderer.caretOffset(atTime: model.sourceTime) })
            #expect(await ticked(host, model))
        }

        #expect(coordinator.updatesForTests == updatesBefore, "playback never runs updateNSView")
        #expect(text.selectionBarRefreshesForTests == barRefreshesBefore)
        #expect(renderer.cutSetDiffCountForTests == 0)
        #expect(renderer.caretMoves > caretMovesBefore)
        #expect(renderer.caretOffset != initialCaretOffset)
        #expect(renderer.currentParagraph == renderer.paragraph(atTime: model.sourceTime))
        #expect(renderer.currentParagraph != initialParagraph)

        // A selection change still runs updateNSView and places the bar from the current signature.
        model.selectedWordIDs = [model.words[1].id]
        #expect(await until(host) { text.barSignature == SelectionBarSignature(model: model) })
        #expect(coordinator.updatesForTests > updatesBefore)
        #expect(text.selectionBarRefreshesForTests > barRefreshesBefore)
        #expect(renderer.cutSetDiffCountForTests == 0)

        // So does a cut, which diffs the cut sets once.
        let updatesBeforeCut = coordinator.updatesForTests
        let barRefreshesBeforeCut = text.selectionBarRefreshesForTests
        model.apply(.cutSelection(ids: [model.words[1].id]), name: "Cut selection")
        #expect(await until(host) { text.barSignature == SelectionBarSignature(model: model) && renderer.cutSetDiffCountForTests == 1 })
        #expect(coordinator.updatesForTests > updatesBeforeCut)
        #expect(text.selectionBarRefreshesForTests > barRefreshesBeforeCut)
        model.sourceTime = model.words[2].start + 0.05
        #expect(await ticked(host, model))
        #expect(renderer.cutSetDiffCountForTests == 1, "the next update diffs no cut set again")
    }

    @Test(.timeLimit(.minutes(1))) func playheadTicksDoNotReevaluateViewerSectionBodyAndKeepAIVoiceTagLive() async throws {
        let app = makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }

        // 1. Plain project without enabled Voice Lab segments: 0 ViewerSection.body evaluations across playhead ticks.
        let plain = EditorModel(document: VoxClipDocument(project: try multiParagraphProject(), demo: true),
                                app: app, preview: DemoPreviewEngine())
        defer { plain.close() }
        plain.mediaResolved = true
        plain.refresh()
        let plainKey = ObjectIdentifier(plain)
        defer { ViewerSection.bodyEvaluationsForTests[plainKey] = nil }

        let (plainWindow, plainHost) = hostWindow(Probed(model: plain, content: ViewerSection(model: plain, columnWidth: 404), height: 227),
                                                  size: CGSize(width: 404, height: 247))
        defer { plainWindow.contentView = nil; plainWindow.close() }
        try #require(await until(plainHost) { ViewerSection.bodyEvaluationsForTests[plainKey, default: 0] > 0 })
        try #require(await ticked(plainHost, plain))

        let bodiesBefore = ViewerSection.bodyEvaluationsForTests[plainKey, default: 0]
        for tick in 1...15 {
            plain.sourceTime = Double(tick) * 0.25
            #expect(await ticked(plainHost, plain))
        }
        #expect(ViewerSection.bodyEvaluationsForTests[plainKey, default: 0] == bodiesBefore, "playback never evaluates the viewer's body")
        // A project change still does, so the count above was live.
        plain.apply(.cutSelection(ids: [plain.words[5].id]), name: "Cut selection")
        #expect(await until(plainHost) { ViewerSection.bodyEvaluationsForTests[plainKey, default: 0] > bodiesBefore })

        // 2. Project with an enabled Voice Lab segment: ViewerSection.body stays put while the AI voice tag flips live.
        let shared = try SharedResources.locate()
        let voicedProject = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        let segment = try #require(voicedProject.voiceLab.segments.first { $0.enabled })
        let voiced = EditorModel(document: VoxClipDocument(project: voicedProject, demo: true),
                                 app: app, preview: DemoPreviewEngine())
        defer { voiced.close() }
        voiced.mediaResolved = true
        voiced.refresh()
        voiced.sourceTime = max(0, segment.replace.start - 0.5)
        let voicedKey = ObjectIdentifier(voiced)
        defer { ViewerSection.bodyEvaluationsForTests[voicedKey] = nil }

        let (voicedWindow, voicedHost) = hostWindow(Probed(model: voiced, content: ViewerSection(model: voiced, columnWidth: 404), height: 227),
                                                    size: CGSize(width: 404, height: 247))
        defer { voicedWindow.contentView = nil; voicedWindow.close() }
        #expect(await until(voicedHost) { DebugRightColumn.texts(in: voicedHost)["viewer.tag"] == "AI modified" })
        try #require(await ticked(voicedHost, voiced))

        let voicedBodies = ViewerSection.bodyEvaluationsForTests[voicedKey, default: 0]
        voiced.sourceTime = segment.replace.start + 0.01
        #expect(await until(voicedHost) { DebugRightColumn.texts(in: voicedHost)["viewer.tag"] == "AI voice" })
        voiced.sourceTime = max(0, segment.replace.start - 0.5)
        #expect(await until(voicedHost) { DebugRightColumn.texts(in: voicedHost)["viewer.tag"] == "AI modified" })
        #expect(await ticked(voicedHost, voiced))
        #expect(ViewerSection.bodyEvaluationsForTests[voicedKey, default: 0] == voicedBodies, "the tag changes without the viewer's body")
    }
}
#endif
