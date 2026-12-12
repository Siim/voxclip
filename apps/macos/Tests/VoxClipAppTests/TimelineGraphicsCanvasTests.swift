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
        #expect(collapsed == [.captions, .titles, .pictures, .effects, .sounds, .music], "an empty Words row is a strip too (G19)")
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
        #expect(canvas.content.joins.map(\.accessibilityLabel) == ["J-cut, voice leads by 0.4 s into Part 2", "Dissolve, 0.5 s into Part 3"])
        #expect(canvas.content.joins.map(\.rowLabel) == ["J · 0.4 s → Part 2", "Dissolve · 0.5 s → Part 3"], "the row names the incoming part (G9)")
        // In the user's language and number format (G10): "0,4 s" where the decimal mark is a comma.
        #expect(spoken == canvas.content.joins.map { $0.accessibilityLabel(.localized) })
        #expect(buttons.map(\.title) == canvas.content.joins.map { $0.rowLabel(.localized) })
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
        let seam = try #require(elements.first { $0.accessibilityLabel() == cut.accessibilityLabel(.localized) })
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
                     ClipPart(id: "p3", startWordId: "t30", endWordId: "t30", audioOffsetSeconds: 0.3),
                     ClipPart(id: "p4", startWordId: "t40", endWordId: "t46", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t46", parts: parts, kind: .story)
        project.edits = ProjectEdits(cutWordIds: ["t23"], clips: [clip], activeClipId: clip.id)
        let model = editor(try app(), project: project)
        model.waveform = DebugTimeline.speech(words: model.words, duration: 60)
        model.captionPages = Self.captionPages(model.words)
        model.sourceTime = 12.4
        model.playhead = model.timelineTime(source: 12.4, on: .edited)
        model.select(model.words[24].id)
        model.select(model.words[25].id, extend: true)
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
        #expect(canvas.trackRows[TimelineItemLane.captions.index].height > 10, "the Words row shows its captions (G19)")
        #expect(!TimelineGraphics.closedCuts(canvas.content.pieces).isEmpty)
        #expect(canvas.content.selection != nil)
        let bitmap = try DebugTimeline.sRGBBitmap(of: canvas)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(bitmap.pixelsWide >= 1440 && bitmap.pixelsHigh >= 260 && png.count > 10_000)
        if let directory = ProcessInfo.processInfo.environment["VOXCLIP_TIMELINE_PNG_DIR"], !directory.isEmpty {
            try png.write(to: URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("timeline-\(name).png"))
        }
    }

    /// G11: a part the edit removes entirely makes no join, first or middle; the splice it leaves is a plain cut.
    @Test func removedPartsMakeNoJoins() throws {
        var middle = try storyProject()
        middle.edits.cutWordIds = ["t20", "t21", "t22", "t23", "t24"]
        let model = editor(try app(), project: middle)
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        #expect(canvas.content.joins.isEmpty && canvas.joinRow == nil, "Part 1 to Part 3 is not the dissolve into Part 3")
        #expect(canvas.video.marks.ramps.isEmpty && canvas.audio.marks.steps.isEmpty)
        var first = try storyProject()
        first.edits.cutWordIds = ["t10", "t11", "t12", "t13"]
        let second = editor(try app(), project: first)
        let other = TimelineCanvasView(model: second)
        defer { other.tearDown(); second.close() }
        other.renderContent()
        other.layout()
        #expect(other.content.joins.map(\.position) == [2], "no join at the start for the first surviving part")
        #expect(other.audio.marks.steps.isEmpty)
    }

    /// G3: two joins close together never cover each other, at the fit and at either edge of the view.
    @Test func closeJoinsTakeSeparateRoomInTheRow() throws {
        var project = try storyProject()
        let parts = [ClipPart(id: "p1", startWordId: "t0", endWordId: "t13"),
                     ClipPart(id: "p2", startWordId: "t20", endWordId: "t21", audioOffsetSeconds: -0.4),
                     ClipPart(id: "p3", startWordId: "t16", endWordId: "t18", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t0", endWordId: "t21", parts: parts, kind: .story)
        project.edits = ProjectEdits(clips: [clip], activeClipId: clip.id)
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        func check(_ label: String) {
            let buttons = (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSButton }.filter { $0 !== canvas.allTracksToggle }
            for (index, button) in buttons.enumerated() {
                #expect(button.frame.width >= 24 && button.frame.height >= 24, "\(label) \(button.frame)")
                #expect(button.frame.minX >= canvas.headerWidth - 0.5 && button.frame.maxX <= canvas.bounds.width + 0.5, "\(label)")
                for other in buttons[..<index] { #expect(!button.frame.insetBy(dx: 0.5, dy: 0.5).intersects(other.frame), "\(label)") }
            }
        }
        #expect(canvas.content.joins.count == 2)
        check("fit")
        let pps = canvas.viewport.ptPerSecond
        for join in canvas.content.joins {
            for edge in [2.0, canvas.viewport.width - 2] {
                canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: pps, origin: join.pictureTime - edge / pps, width: canvas.viewport.width))
                check("edge \(edge)")
            }
        }
    }

    /// G5 and G6: an item in a collapsed lane takes no click, edge or cursor; VoiceOver reaches it in the sliver, and its
    /// first step opens the lane without moving it. Selection changes lay the lanes out again by themselves.
    @Test func collapsedItemsTakeNoPointerAndOpenFromVoiceOver() throws {
        var project = try project()
        let title = ClipEffect(id: "g5-title", clipId: "clip-1", kind: .title, start: 11, end: 13, text: "Title", position: .top)
        project.clipEffects = [title]
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let lane = TimelineItemLane.titles
        #expect(canvas.trackRows[lane.index].height == 10)
        let fragment = try #require(canvas.itemFragments.first { $0.display.item.id == .effect(title.id) })
        let sliver = canvas.convert(canvas.effects.frame, from: canvas.trackClip)
        #expect(sliver.contains(fragment.rect), "painted in its sliver, \(fragment.rect) in \(sliver)")
        let point = NSPoint(x: fragment.rect.midX, y: fragment.rect.midY)
        #expect(canvas.item(at: point) == nil && !canvas.isConnectedLane(at: point) && canvas.itemEdgeCursorRects.isEmpty)
        canvas.mouseDown(with: try mouse(.leftMouseDown, point, in: canvas))
        canvas.mouseUp(with: try mouse(.leftMouseUp, point, in: canvas))
        #expect(model.timelineItemSelection.isEmpty && model.project.clipEffects == [title])
        let element = try #require(canvas.itemAXElements[.effect(title.id)])
        #expect(sliver.insetBy(dx: 0, dy: -0.5).contains(element.accessibilityFrameInParentSpace()))
        #expect(element.accessibilityPerformIncrement())
        #expect(model.timelineItemSelection == [.effect(title.id)] && model.project.clipEffects == [title])
        canvas.apply()
        #expect(canvas.effects.frame.height > 10, "selecting opens the lane")
        model.selectTimelineItems([])
        canvas.apply()
        #expect(canvas.effects.frame.height == 10, "deselecting closes it without a forced layout (G6)")
    }

    /// G18: one rule draws the seams and resolves a double-click, so a cut hidden beside a drawn seam never restores in
    /// its place; the drawn seam says how many it stands beside.
    @Test func aDoubleClickRestoresOnlyTheCutItsSeamNames() throws {
        var project = try project()
        project.edits.cutWordIds = ["t14", "t16"]
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let cuts = TimelineGraphics.closedCuts(canvas.content.pieces)
        #expect(cuts.count == 2)
        let pps = 3 / (cuts[1].time - cuts[0].time)
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: pps, origin: cuts[0].time - 100 / pps, width: canvas.viewport.width))
        let header = Double(canvas.headerWidth)
        canvas.audio.display()
        #expect(canvas.seamMarks.map(\.cut) == [cuts[0]] && canvas.seamMarks.first?.hidden == 1)
        // Drawn on whole device pixels, so within half a point of the rule's x.
        let drawnSeams = canvas.audio.drawn.seams.map(Double.init), ruled = canvas.seamMarks.map { header + $0.x }
        #expect(drawnSeams.count == ruled.count && zip(drawnSeams, ruled).allSatisfy { abs($0 - $1) <= 0.5 })
        let labels = (canvas.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() }
        #expect(labels.contains { $0.hasPrefix("Cut, ") && $0.hasSuffix("1 more cut close by") })
        let x = canvas.headerWidth + CGFloat(canvas.viewport.x(cuts[1].time))
        let y = canvas.trackRows[TimelineItemLane.voice.index].y + 8
        canvas.mouseDown(with: try mouse(.leftMouseDown, NSPoint(x: x, y: y), in: canvas, clicks: 2))
        canvas.mouseUp(with: try mouse(.leftMouseUp, NSPoint(x: x, y: y), in: canvas, clicks: 2))
        #expect(model.project.edits.cutWordIds == ["t16"], "the drawn seam names the first cut; the hidden one stays")
    }

    /// G17: a seam's element survives a redraw, so VoiceOver keeps its place.
    @Test func seamElementsKeepTheirIdentityAcrossRedraws() throws {
        let model = editor(try app(), project: try project())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        func seams() -> [NSAccessibilityElement] {
            (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }.filter { $0.accessibilityLabel()?.hasPrefix("Cut, ") == true }
        }
        let before = seams()
        #expect(!before.isEmpty)
        canvas.apply()
        #expect(zip(before, seams()).allSatisfy { $0 === $1 } && seams().count == before.count)
    }

    /// G13: a 5 ms cut is hatched once the zoom gives it more than half a point, from the lanes' real inputs.
    @Test func shortCutsHatchAtHighZoom() throws {
        var project = try project()
        // A 5 ms word between neighbours that touch it, so cutting it removes 5 ms and no pause.
        project.transcript?.words[13].end = 14
        project.transcript?.words[14].end = 14.005
        project.transcript?.words[15].start = 14.005
        project.edits.cutWordIds = ["t14"]
        let model = editor(try app(), project: project)
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        model.showsCuts = true
        canvas.renderContent()
        canvas.layout()
        let cut = try #require(canvas.content.removed.first { $0.overlaps(14..<14.005) }, "\(canvas.content.removed)")
        #expect(cut.upperBound - cut.lowerBound < 0.02)
        canvas.auditViewport(TimelineViewport(axis: .source, ptPerSecond: 300, origin: 13.5, width: canvas.viewport.width))
        let x = canvas.headerWidth + CGFloat(canvas.viewport.x(cut.lowerBound))
        #expect(canvas.audio.marks.hatches.contains { $0.lowerBound <= x + 0.01 && $0.upperBound - $0.lowerBound >= 0.5 })
    }

    /// G16: only joins that reach the view get a control, a step or a ramp.
    @Test func marksAndJoinControlsAreBuiltOnlyInView() throws {
        let model = editor(try app(), project: try storyProject())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let join = try #require(canvas.content.joins.first)
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: 300, origin: join.pictureTime - 1, width: canvas.viewport.width))
        let buttons = (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSButton }.filter { $0 !== canvas.allTracksToggle }
        #expect(buttons.count == 1 && canvas.audio.marks.steps.count == 1)
        #expect(canvas.video.marks.ramps.isEmpty, "the dissolve into Part 3 is seconds away")
    }

    /// G1, G14 and G19: timecodes keep clear of part boundaries; the needle and brackets have halos and a seam has an
    /// edge each side; the Words row opens when it has captions.
    @Test func marksKeepClearOfEachOtherAndTheWordsRowFollowsItsContent() throws {
        var project = try storyProject()
        // The first edit lands just after a timecode's tick, as at 6 s in the first renders.
        let parts = [ClipPart(id: "p1", startWordId: "t10", endWordId: "t15"),
                     ClipPart(id: "p2", startWordId: "t20", endWordId: "t24", audioOffsetSeconds: -0.4),
                     ClipPart(id: "p3", startWordId: "t16", endWordId: "t18", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t24", parts: parts, kind: .story)
        project.edits = ProjectEdits(clips: [clip], activeClipId: clip.id)
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let edit = try #require(canvas.content.partMarkers.first { $0.seamLabel != nil }?.range.lowerBound)
        var labelled = 0
        for pps in stride(from: 30.0, through: 240, by: 6) {
            canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: pps, origin: edit - 300 / pps, width: canvas.viewport.width))
            canvas.ruler.display()
            let boundaries = canvas.content.partMarkers.filter { $0.seamLabel != nil }.map { canvas.headerWidth + CGFloat(canvas.viewport.x($0.range.lowerBound)) }
            labelled += canvas.ruler.labels.count
            for label in canvas.ruler.labels {
                #expect(!boundaries.contains { $0 + 1.5 >= label.lowerBound && $0 - 1.5 <= label.upperBound }, "\(pps) pt/s \(label)")
            }
        }
        #expect(labelled > 0)
        #expect(canvas.overlay.lineHalo.frame.width == 3 && canvas.overlay.lineHalo.frame.midX == canvas.overlay.line.frame.midX)
        model.select(model.words[11].id)
        model.select(model.words[12].id, extend: true)
        canvas.renderContent()
        #expect(!canvas.overlay.bracketHalo.isHidden && canvas.overlay.bracketHalo.path == canvas.overlay.brackets.path)
        #expect(canvas.overlay.bracketHalo.lineWidth == TimelineOverlayView.bracketStroke + 2)
        #expect(TimelineAudioLane.cutSeam(at: 10, height: 30).map(\.minX) == [7, 8, 10])
        #expect(canvas.trackRows[TimelineItemLane.captions.index].height == 10)
        model.captionPages = Self.captionPages(model.words)
        canvas.renderContent()
        #expect(canvas.trackRows[TimelineItemLane.captions.index].height > 10 && !canvas.content.cues.isEmpty)
    }

    /// Synthetic caption pages, three words each.
    static func captionPages(_ words: [TimedWord]) -> [CaptionPage] {
        stride(from: 0, to: words.count, by: 3).map { start in
            let group = words[start..<min(words.count, start + 3)]
            let rect = CaptionRect(x: 0, y: 0, width: 1, height: 1)
            return CaptionPage(index: start / 3, words: group.map { CaptionWord(id: $0.id, text: $0.text, start: $0.start, end: $0.end) },
                               start: group.first?.start ?? 0, end: group.last?.end ?? 0, fontPx: 40, block: rect, visual: rect)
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
