#if DEBUG
import AppKit
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// Settings for an editor in a temporary data folder: nothing loads or saves.
private actor GraphicsTestSettings: SettingsStore {
    func load() async throws -> SettingsDocument { SettingsDocument(values: ["update.autoCheck": .bool(false)]) }
    func save(_ settings: SettingsDocument) async throws {}
    func flush() async throws {}
}

/// The timeline's graphics on the Mac (issue #136, doc/design.md §5.2): the default lanes and All tracks, the join
/// row and its labels, the stepped voice edge and the ramps, closed-cut seams, the Source hatch, the ink needle and
/// the range brackets. No window is shown; each test has its own data folder.
@Suite("Timeline graphics", .serialized, .offlineFixtures)
@MainActor struct TimelineGraphicsCanvasTests {
    @Test func wordsPartsAndVoiceShowUntilAllTracksPerProject() throws {
        let app = try app()
        let model = editor(app, project: try project())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.layout()
        let collapsed = TimelineItemLane.allCases.filter { canvas.trackRows[$0.index].height == 10 }
        #expect(collapsed == [.titles, .pictures, .effects, .sounds, .music])
        #expect(!model.timelineAllTracks)
        let revision = model.projectRevision
        let toggle = canvas.allTracksToggle
        #expect(toggle.accessibilityLabel() == "All tracks" && toggle.state == .off && !toggle.isHidden)
        #expect(toggle.frame.height >= 24 && toggle.frame.maxX <= canvas.headerWidth)
        #expect(try #require(canvas.accessibilityChildren()).contains { ($0 as? NSButton) === toggle })
        toggle.performClick(nil)
        #expect(model.timelineAllTracks && toggle.state == .on)
        #expect(TimelineItemLane.allCases.allSatisfy { canvas.trackRows[$0.index].height > 10 })
        #expect(app.bool("ui.timeline.allTracks.\(model.project.id)"))
        #expect(model.projectRevision == revision, "All tracks is a view setting, never in the project file")
        var other = try project()
        other.id = "another-project"
        let second = editor(app, project: other)
        defer { second.close() }
        #expect(!second.timelineAllTracks)
    }

    @Test func joinRowNamesEachJoinAndOpensItsControls() throws {
        let model = editor(try app(), project: try storyProject())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let buttons = try #require(canvas.accessibilityChildren()).compactMap { $0 as? NSButton }.filter { $0 !== canvas.allTracksToggle }
        let spoken = buttons.map { $0.accessibilityLabel() ?? "" }
        #expect(spoken == ["J-cut, voice leads by 0.4 s into Part 2", "Dissolve, 0.5 s into Part 3"])
        #expect(buttons.map(\.title) == ["J · 0.4 s", "Dissolve · 0.5 s"])
        let row = try #require(canvas.joinRow)
        for button in buttons {
            #expect(button.frame.width >= 24 && button.frame.height >= 24, "\(button.frame)")
            #expect(button.frame.minY >= row.y - canvas.rulerRow.maxY - canvas.verticalOffset - 0.5)
        }
        buttons[0].performClick(nil)
        #expect(model.selectedStoryJoin?.id == "p2")
    }

    @Test func voiceStepsByTheOffsetAndPicturesRampOverTheDuration() throws {
        let model = editor(try app(), project: try storyProject())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let pps = CGFloat(canvas.viewport.ptPerSecond)
        let step = try #require(canvas.audio.marks.steps.first)
        #expect(canvas.audio.marks.steps.count == 1)
        #expect(abs(step.voice - step.picture + 0.4 * pps) < 0.01, "J: the voice edge 0.4 s before the picture's")
        let ramp = try #require(canvas.video.marks.ramps.first)
        #expect(canvas.video.marks.ramps.count == 1 && ramp.shape == .cross)
        #expect(abs(ramp.upper - ramp.lower - 0.5 * pps) < 0.01)
    }

    @Test func closedCutsAreCoralSeamsThatSayWhatTheyRemoved() throws {
        let model = editor(try app(), project: try project())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let cut = try #require(TimelineGraphics.closedCuts(canvas.content.pieces).first)
        let elements = try #require(canvas.accessibilityChildren()).compactMap { $0 as? NSAccessibilityElement }
        let seam = try #require(elements.first { $0.accessibilityLabel() == cut.accessibilityLabel })
        #expect(cut.accessibilityLabel.hasPrefix("Cut, ") && cut.accessibilityLabel.hasSuffix(" s removed"))
        #expect(seam.accessibilityFrame().width >= 24 || seam.accessibilityFrameInParentSpace().width >= 24)
    }

    @Test func aDoubleClickWithinTwelvePointsOfASeamRestoresIt() throws {
        let model = editor(try app(), project: try project())
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let cut = try #require(TimelineGraphics.closedCuts(canvas.content.pieces).first)
        let x = canvas.headerWidth + CGFloat(canvas.viewport.x(cut.time)) + 10
        let y = canvas.trackRows[TimelineItemLane.voice.index].y + 8
        canvas.mouseDown(with: try mouse(.leftMouseDown, NSPoint(x: x, y: y), in: canvas, clicks: 2))
        canvas.mouseUp(with: try mouse(.leftMouseUp, NSPoint(x: x, y: y), in: canvas, clicks: 2))
        #expect(model.project.edits.cutWordIds.isEmpty, "10 pt from the seam is inside its 24 pt target")
    }

    @Test func sourceHatchesTheRemovedTakeOnPartsAndVoice() throws {
        let model = editor(try app(), project: try project())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        model.showsCuts = true
        canvas.renderContent()
        canvas.layout()
        #expect(!canvas.content.removed.isEmpty)
        let expected = TimelineGraphics.hatchSpans(canvas.content.removed, origin: canvas.viewport.origin,
                                                   pointsPerSecond: canvas.viewport.ptPerSecond, width: canvas.viewport.width)
            .map { (canvas.headerWidth + CGFloat($0.lowerBound))...(canvas.headerWidth + CGFloat($0.upperBound)) }
        #expect(!expected.isEmpty)
        #expect(canvas.audio.marks.hatches == expected)
        #expect(canvas.video.marks.hatches == expected)
    }

    @Test func thePlayheadIsAnInkNeedleAndARangeHasBrackets() throws {
        let model = editor(try app(), project: try project())
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        var ink = NSColor.clear.cgColor
        canvas.overlay.effectiveAppearance.performAsCurrentDrawingAppearance { ink = DesignValues.nsColor("timeline.playhead").cgColor }
        #expect(canvas.overlay.line.backgroundColor == ink)
        #expect(canvas.overlay.head.fillColor == ink)
        #expect(canvas.overlay.brackets.isHidden)
        model.select(model.words[11].id)
        model.select(model.words[12].id, extend: true)
        canvas.renderContent()
        let selection = try #require(canvas.content.selection)
        #expect(!canvas.overlay.brackets.isHidden)
        let bounds = try #require(canvas.overlay.brackets.path?.boundingBoxOfPath)
        #expect(abs(bounds.minX - CGFloat(canvas.viewport.x(selection.lowerBound))) <= TimelineOverlayView.bracketStroke)
        #expect(abs(bounds.maxX - CGFloat(canvas.viewport.x(selection.upperBound))) <= TimelineOverlayView.bracketStroke)
    }

    /// The maintainer's picture (issue #136): one synthetic story timeline at 1440 × 260 with a closed cut, a J-cut,
    /// an L-cut, a dissolve, a selected range and the playhead, drawn offscreen in light and dark. With
    /// `VOXCLIP_TIMELINE_PNG_DIR` set it writes timeline-light.png and timeline-dark.png there; otherwise it only
    /// checks that both draw.
    @Test(arguments: [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)])
    func rendersTheFixtureTimelineOffscreen(_ name: String, _ appearance: NSAppearance.Name) throws {
        var project = try project()
        let parts = [ClipPart(id: "p1", startWordId: "t10", endWordId: "t15"),
                     ClipPart(id: "p2", startWordId: "t20", endWordId: "t26", audioOffsetSeconds: -0.4),
                     ClipPart(id: "p3", startWordId: "t30", endWordId: "t35", audioOffsetSeconds: 0.3),
                     ClipPart(id: "p4", startWordId: "t40", endWordId: "t46", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t46", parts: parts, kind: .story)
        project.edits = ProjectEdits(cutWordIds: ["t23"], clips: [clip], activeClipId: clip.id)
        let model = editor(try app(), project: project)
        model.waveform = DebugTimeline.speech(words: model.words, duration: 60)
        model.sourceTime = 12.4
        model.playhead = model.timelineTime(source: 12.4, on: .edited)
        model.select(model.words[32].id)
        model.select(model.words[33].id, extend: true)
        let canvas = TimelineCanvasView(model: model)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1440, height: 260), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = canvas
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.followPlayhead()
        canvas.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        #expect(canvas.content.joins.count == 3)
        #expect(!TimelineGraphics.closedCuts(canvas.content.pieces).isEmpty)
        #expect(canvas.content.selection != nil)
        let bitmap = try DebugTimeline.sRGBBitmap(of: canvas)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(bitmap.pixelsWide >= 1440 && bitmap.pixelsHigh >= 260 && png.count > 10_000)
        if let directory = ProcessInfo.processInfo.environment["VOXCLIP_TIMELINE_PNG_DIR"], !directory.isEmpty {
            try png.write(to: URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("timeline-\(name).png"))
        }
    }

    // MARK: Helpers

    private func app() throws -> AppModel {
        let parent = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("voxclip-graphics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Cache"), withIntermediateDirectories: true)
        return AppModel(settingsStore: GraphicsTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
    }

    /// A 60-second take of one-second synthetic words with Clip 1 on words 10–29, words 14 and 15 cut.
    private func project() throws -> Project {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        project.media.source.durationSeconds = 60
        project.transcript?.durationSeconds = 60
        project.transcript?.words = (0..<60).map { index in
            let start = Double(index)
            return TimedWord(id: "t\(index)", text: index % 10 == 9 ? "word." : "word", start: start, end: start + 0.8)
        }
        let clip = ClipRange(id: "clip-1", startWordId: "t10", endWordId: "t29")
        project.edits = ProjectEdits(cutWordIds: ["t14", "t15"], clips: [clip], activeClipId: clip.id)
        return project
    }

    /// The same take as a three-part story: a J-cut into part 2 and a dissolve into part 3.
    private func storyProject() throws -> Project {
        var project = try project()
        let parts = [ClipPart(id: "p1", startWordId: "t10", endWordId: "t13"),
                     ClipPart(id: "p2", startWordId: "t20", endWordId: "t24", audioOffsetSeconds: -0.4),
                     ClipPart(id: "p3", startWordId: "t16", endWordId: "t18", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t24", parts: parts, kind: .story)
        project.edits = ProjectEdits(clips: [clip], activeClipId: clip.id)
        return project
    }

    private func editor(_ app: AppModel, project: Project) -> EditorModel {
        EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
    }

    private func windowed(_ model: EditorModel) -> (canvas: TimelineCanvasView, window: NSWindow) {
        let canvas = TimelineCanvasView(model: model)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1056, height: TimelineMetrics.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        return (canvas, window)
    }

    private func mouse(_ type: NSEvent.EventType, _ point: NSPoint, in canvas: NSView, clicks: Int = 1) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                        windowNumber: canvas.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }
}
#endif
