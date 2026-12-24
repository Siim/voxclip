#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// Deterministic checks for F3: playhead ticks must not trigger `TranscriptTextView.updateNSView`,
/// `ViewerSection.body`, selection-bar string formatting, or cut-set symmetric differences, while keeping
/// the caret, current-paragraph gutter marker, selection bar, and AI voice tag working as before.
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

    private func flush(_ host: NSView) async {
        for _ in 0..<8 {
            await Task.yield()
            host.layoutSubtreeIfNeeded()
        }
        try? await Task.sleep(for: .milliseconds(5))
        host.layoutSubtreeIfNeeded()
    }

    private func findTranscriptView(in root: NSView) -> TranscriptNSTextView? {
        if let text = root as? TranscriptNSTextView { return text }
        for child in root.subviews {
            if let found = findTranscriptView(in: child) { return found }
        }
        return nil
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

        let (window, host) = hostWindow(TranscriptTextView(model: model), size: CGSize(width: 640, height: 480))
        defer { window.contentView = nil; window.close() }
        await flush(host)

        let text = try #require(findTranscriptView(in: host))
        let renderer = try #require(text.renderer)
        try #require(renderer.paragraphs.count >= 3, "Expected at least 3 paragraphs, got \(renderer.paragraphs.count)")
        let initialParagraph = renderer.currentParagraph
        let initialCaretOffset = renderer.caretOffset

        TranscriptTextView.updateNSViewCountForTests = 0
        TranscriptNSTextView.selectionBarRefreshCountForTests = 0
        TranscriptNSTextView.selectionBarSignatureStringFormatsForTests = 0
        renderer.cutSetDiffCountForTests = 0
        let caretMovesBefore = renderer.caretMoves

        // Advance playhead across words spanning all three paragraphs.
        for word in model.words.dropFirst() {
            model.sourceTime = word.start + 0.05
            await flush(host)
        }

        #expect(TranscriptTextView.updateNSViewCountForTests == 0)
        #expect(TranscriptNSTextView.selectionBarRefreshCountForTests == 0)
        #expect(TranscriptNSTextView.selectionBarSignatureStringFormatsForTests == 0)
        #expect(renderer.cutSetDiffCountForTests == 0)
        #expect(renderer.caretMoves > caretMovesBefore)
        #expect(renderer.caretOffset == renderer.caretOffset(atTime: model.sourceTime))
        #expect(renderer.caretOffset != initialCaretOffset)
        #expect(renderer.currentParagraph == renderer.paragraph(atTime: model.sourceTime))
        #expect(renderer.currentParagraph != initialParagraph)

        // Selection and cut changes still drive updateNSView and refresh the selection bar without string-formatting sets.
        model.selectedWordIDs = [model.words[1].id]
        await flush(host)
        #expect(TranscriptTextView.updateNSViewCountForTests > 0)
        #expect(TranscriptNSTextView.selectionBarRefreshCountForTests > 0)
        #expect(TranscriptNSTextView.selectionBarSignatureStringFormatsForTests == 0)
        #expect(renderer.cutSetDiffCountForTests == 0)

        let updatesBeforeCut = TranscriptTextView.updateNSViewCountForTests
        let barRefreshesBeforeCut = TranscriptNSTextView.selectionBarRefreshCountForTests
        model.apply(.cutSelection(ids: [model.words[1].id]), name: "Cut selection")
        await flush(host)
        #expect(TranscriptTextView.updateNSViewCountForTests > updatesBeforeCut)
        #expect(TranscriptNSTextView.selectionBarRefreshCountForTests > barRefreshesBeforeCut)
        #expect(TranscriptNSTextView.selectionBarSignatureStringFormatsForTests == 0)
        #expect(renderer.cutSetDiffCountForTests == 1)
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

        let (plainWindow, plainHost) = hostWindow(ViewerSection(model: plain, columnWidth: 404), size: CGSize(width: 404, height: 227))
        defer { plainWindow.contentView = nil; plainWindow.close() }
        await flush(plainHost)

        ViewerSection.bodyEvaluationsForTests = 0
        for tick in 1...15 {
            plain.sourceTime = Double(tick) * 0.25
            await flush(plainHost)
        }
        #expect(ViewerSection.bodyEvaluationsForTests == 0)

        // 2. Project with an enabled Voice Lab segment: ViewerSection.body stays at 0 while the AI voice tag flips live.
        let shared = try SharedResources.locate()
        let voicedProject = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        let segment = try #require(voicedProject.voiceLab.segments.first { $0.enabled })
        let voiced = EditorModel(document: VoxClipDocument(project: voicedProject, demo: true),
                                 app: app, preview: DemoPreviewEngine())
        defer { voiced.close() }
        voiced.mediaResolved = true
        voiced.refresh()
        voiced.sourceTime = max(0, segment.replace.start - 0.5)

        let (voicedWindow, voicedHost) = hostWindow(ViewerSection(model: voiced, columnWidth: 404), size: CGSize(width: 404, height: 227))
        defer { voicedWindow.contentView = nil; voicedWindow.close() }
        await flush(voicedHost)
        #expect(DebugRightColumn.texts(in: voicedHost)["viewer.tag"] == "AI modified")

        ViewerSection.bodyEvaluationsForTests = 0
        voiced.sourceTime = segment.replace.start + 0.01
        await flush(voicedHost)
        #expect(DebugRightColumn.texts(in: voicedHost)["viewer.tag"] == "AI voice")
        #expect(ViewerSection.bodyEvaluationsForTests == 0)

        voiced.sourceTime = max(0, segment.replace.start - 0.5)
        await flush(voicedHost)
        #expect(DebugRightColumn.texts(in: voicedHost)["viewer.tag"] == "AI modified")
        #expect(ViewerSection.bodyEvaluationsForTests == 0)
    }
}
#endif
