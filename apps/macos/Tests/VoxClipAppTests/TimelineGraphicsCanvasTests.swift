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
        func check(_ label: String, showing join: TimelineJoinGraphic? = nil) {
            let buttons = (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSButton }.filter { $0 !== canvas.allTracksToggle }
            if let join {
                #expect(buttons.contains { $0.accessibilityLabel()?.hasSuffix("Part \(join.position + 1)") == true }, "\(label): its control shows (K11)")
            }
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
                check("edge \(edge)", showing: join)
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

    /// K2: a double-click on a collapsed strip beside an Edited seam restores nothing; in the open A1 row it restores.
    @Test func aDoubleClickOnACollapsedStripRestoresNothing() throws {
        var project = try project()
        project.edits.cutWordIds = ["t14"]
        let title = ClipEffect(id: "k2-title", clipId: "clip-1", kind: .title, start: 13, end: 16, text: "Title", position: .top)
        project.clipEffects = [title]
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let cut = try #require(TimelineGraphics.closedCuts(canvas.content.pieces).first)
        #expect(canvas.seamMarks.map(\.cut) == [cut])
        let x = canvas.headerWidth + CGFloat(canvas.viewport.x(cut.time)) + 3
        let sliver = canvas.convert(canvas.effects.frame, from: canvas.trackClip)
        #expect(canvas.trackRows[TimelineItemLane.titles.index].height == 10 && sliver.height == 10)
        func doubleClick(_ point: NSPoint) throws {
            canvas.mouseDown(with: try mouse(.leftMouseDown, point, in: canvas, clicks: 2))
            canvas.mouseUp(with: try mouse(.leftMouseUp, point, in: canvas, clicks: 2))
        }
        try doubleClick(NSPoint(x: x, y: sliver.midY))
        #expect(model.project.edits.cutWordIds == ["t14"], "a collapsed strip restores nothing")
        try doubleClick(NSPoint(x: x, y: canvas.trackRows[TimelineItemLane.voice.index].y + 8))
        #expect(model.project.edits.cutWordIds.isEmpty, "the open A1 row restores the seam it shows")
    }

    /// L1: Source follows the same rule. A double-click on a collapsed strip right above a cut word restores nothing;
    /// in the open V1 row over the same word it restores.
    @Test func aDoubleClickOnACollapsedSourceStripRestoresNothing() throws {
        var project = try project()
        project.edits.cutWordIds = ["t14"]
        let title = ClipEffect(id: "l1-title", clipId: "clip-1", kind: .title, start: 13, end: 16, text: "Title", position: .top)
        project.clipEffects = [title]
        let model = editor(try app(), project: project)
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        #expect(canvas.content.axis == .source)
        let word = try #require(model.words.first { $0.id == "t14" })
        let time: Double = model.timelineTime(source: (word.start + word.end) / 2, on: .source)
        let x: CGFloat = canvas.headerWidth + CGFloat(canvas.viewport.x(time))
        let sliver = canvas.convert(canvas.effects.frame, from: canvas.trackClip)
        #expect(canvas.trackRows[TimelineItemLane.titles.index].height == 10 && sliver.height == 10)
        func doubleClick(_ point: NSPoint) throws {
            canvas.mouseDown(with: try mouse(.leftMouseDown, point, in: canvas, clicks: 2))
            canvas.mouseUp(with: try mouse(.leftMouseUp, point, in: canvas, clicks: 2))
        }
        try doubleClick(NSPoint(x: x, y: sliver.midY))
        #expect(model.project.edits.cutWordIds == ["t14"], "a collapsed Source strip restores nothing")
        try doubleClick(NSPoint(x: x, y: canvas.trackRows[TimelineItemLane.video.index].y + 8))
        #expect(model.project.edits.cutWordIds.isEmpty, "the open V1 row restores the cut word under the pointer")
    }

    /// M2: on Source only a drawn hatch restores. Fitted Full Take keeps a blank second of lane before the take, and a
    /// double-click there restores nothing, though the cut first word starts at 0; inside that word's hatch it restores.
    @Test func aDoubleClickBesideTheTakeOnSourceRestoresNothing() throws {
        var project = try project()
        project.edits.cutWordIds = ["t0"]
        project.edits.activeClipId = nil
        let model = editor(try app(), project: project)
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        canvas.fitClip()
        #expect(canvas.content.axis == .source && canvas.viewport.origin == -1)
        let y: CGFloat = canvas.trackRows[TimelineItemLane.video.index].y + 8
        func doubleClick(at time: Double) throws {
            let point = NSPoint(x: canvas.headerWidth + CGFloat(canvas.viewport.x(time)), y: y)
            canvas.mouseDown(with: try mouse(.leftMouseDown, point, in: canvas, clicks: 2))
            canvas.mouseUp(with: try mouse(.leftMouseUp, point, in: canvas, clicks: 2))
        }
        try doubleClick(at: -0.5)
        #expect(model.project.edits.cutWordIds == ["t0"], "the blank lane before the take restores nothing")
        try doubleClick(at: 0.4)
        #expect(model.project.edits.cutWordIds.isEmpty, "the hatch over the cut first word restores it")
    }

    /// M3: the seams the lanes show, VoiceOver reads and a double-click restores follow the width the lanes draw and clip
    /// to. At 2× (a canvas outside a window), narrowing the lane by one device pixel, 944 to 943.5 pt, clips the last pixel
    /// of a coral that ends at x 944, so that seam leaves; growing the lane back brings it back.
    @Test func aOneDevicePixelResizeMovesTheSeamsWithTheLane() throws {
        let model = editor(try app(), project: try project())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        let height: CGFloat = TimelineMetrics.height
        func resize(lane: CGFloat) {
            canvas.setFrameSize(NSSize(width: TimelineMetrics.header + lane, height: height))
            canvas.layout()
        }
        resize(lane: 944)
        canvas.renderContent()
        canvas.layout()
        #expect(canvas.headerWidth == TimelineMetrics.header)
        let cut = try #require(TimelineGraphics.closedCuts(canvas.content.pieces).first)
        let pps: Double = 40
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: pps, origin: cut.time - 944 / pps, width: canvas.viewport.width))
        func shown() -> Bool { canvas.seamMarks.contains { $0.cut == cut } }
        func read() -> Bool {
            (canvas.accessibilityChildren() ?? []).contains { ($0 as? NSAccessibilityElement)?.accessibilityLabel()?.hasPrefix("Cut, ") == true }
        }
        let point = NSPoint(x: TimelineMetrics.header + 943, y: canvas.trackRows[TimelineItemLane.voice.index].y + 8)
        #expect(canvas.viewport.width == 944 && shown() && read())
        resize(lane: 943.5)
        #expect(canvas.viewport.width == 943.5)
        #expect(!shown() && !read(), "a coral whose last device pixel the lane clips is not a seam")
        canvas.restoreCut(at: point)
        #expect(model.project.edits.cutWordIds == ["t14", "t15"], "nor does a double-click restore it")
        resize(lane: 944)
        #expect(shown() && read(), "the whole coral shows again")
        canvas.restoreCut(at: point)
        #expect(model.project.edits.cutWordIds.isEmpty)
    }

    /// VM1: a move to a display with another backing scale keeps the point frame, so no layout runs. The seams still
    /// follow the new device pixels: a coral the 2x lane clips leaves VoiceOver and restore, and comes back at 1x.
    @Test func aBackingScaleChangeMovesTheSeamsWithTheDevicePixels() throws {
        let model = editor(try app(), project: try project())
        let canvas = TimelineCanvasView(model: model)
        defer { canvas.tearDown(); model.close() }
        canvas.setFrameSize(NSSize(width: TimelineMetrics.header + 944, height: TimelineMetrics.height))
        canvas.layout()
        canvas.renderContent()
        canvas.layout()
        let cut = try #require(TimelineGraphics.closedCuts(canvas.content.pieces).first)
        let pps: Double = 40
        let header = Double(TimelineMetrics.header)
        canvas.auditSeamDevice = (1, header)
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: pps, origin: cut.time - 944.3 / pps, width: canvas.viewport.width))
        func shown() -> Bool { canvas.seamMarks.contains { $0.cut == cut } }
        func read() -> Bool {
            (canvas.accessibilityChildren() ?? []).contains { ($0 as? NSAccessibilityElement)?.accessibilityLabel()?.hasPrefix("Cut, ") == true }
        }
        #expect(canvas.viewport.width == 944)
        #expect(shown() && read(), "at 1x the coral at x 944.3 snaps inside the lane")
        canvas.auditSeamDevice = (2, header * 2)
        canvas.viewDidChangeBackingProperties()
        #expect(!shown() && !read(), "at 2x the lane clips its last device pixel, so it is no seam")
        let point = NSPoint(x: TimelineMetrics.header + 943.5, y: canvas.trackRows[TimelineItemLane.voice.index].y + 8)
        canvas.restoreCut(at: point)
        #expect(model.project.edits.cutWordIds == ["t14", "t15"], "nor does a double-click restore it")
        canvas.auditSeamDevice = (1, header)
        canvas.viewDidChangeBackingProperties()
        #expect(shown() && read(), "back at 1x it is whole again")
    }

    /// K7: a pan never hands one join's control to another: the surviving control is the same one and opens its own part.
    @Test func aPanKeepsEachJoinsOwnControl() throws {
        let model = editor(try app(), project: try storyProject())
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        func buttons() -> [NSButton] {
            (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSButton }.filter { $0 !== canvas.allTracksToggle }
        }
        let joins = canvas.content.joins.sorted { $0.pictureTime < $1.pictureTime }
        #expect(joins.map(\.position) == [1, 2])
        let pps = 40.0
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: pps, origin: joins[0].pictureTime - 1, width: canvas.viewport.width))
        let third = try #require(buttons().first { $0.accessibilityLabel()?.hasSuffix("Part 3") == true })
        #expect(buttons().count == 2)
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: pps, origin: joins[0].pictureTime + 0.05, width: canvas.viewport.width))
        #expect(buttons().count == 1 && buttons().first === third, "Part 3 keeps its own control")
        third.performClick(nil)
        #expect(model.storyJoinPartID == "p3")
    }

    /// K8: opening a collapsed item from VoiceOver plans the join row its reveal brings into view before scrolling, so a
    /// join line the pan adds never pushes the item out of the tracks or out of VoiceOver's tree.
    @Test func revealingACollapsedItemKeepsItInView() throws {
        var project = try project()
        let parts = [ClipPart(id: "p1", startWordId: "t10", endWordId: "t29"),
                     ClipPart(id: "p2", startWordId: "t30", endWordId: "t30", audioOffsetSeconds: -0.4),
                     ClipPart(id: "p3", startWordId: "t31", endWordId: "t50", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t50", parts: parts, kind: .story)
        project.edits = ProjectEdits(clips: [clip], activeClipId: clip.id)
        let sound = ClipEffect(id: "k8-sound", clipId: clip.id, kind: .sound, start: 29.6, end: 45,
                               sound: .init(source: .bundled, id: "pop", durationSeconds: 16, title: "Pop", license: "cc0"))
        project.clipEffects = [sound]
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let id = TimelineItemID.effect(sound.id)
        let joins = canvas.content.joins.sorted { $0.pictureTime < $1.pictureTime }
        #expect(joins.count == 2)
        // Two joins a second apart crowd onto two lines at 30 pt/s; the view starts past both, so the row needs one.
        let away = { TimelineViewport(axis: .edited, ptPerSecond: 30, origin: joins[1].pictureTime + 1, width: canvas.viewport.width) }
        canvas.auditViewport(away())
        #expect(canvas.joinLines == 1)
        // The window ends the tracks where the open S1 row ends with one join line.
        model.selectTimelineItems([id])
        canvas.apply()
        let bottom = canvas.trackRows[TimelineItemLane.sounds.index].maxY
        model.selectTimelineItems([])
        canvas.apply()
        window.setContentSize(NSSize(width: 1056, height: bottom + 10))
        canvas.layout()
        canvas.auditViewport(away())
        #expect(canvas.trackRows[TimelineItemLane.sounds.index].height == 10)
        let element = try #require(canvas.itemAXElements[id])
        #expect(element.accessibilityPerformIncrement())
        canvas.apply()
        #expect(model.timelineItemSelection == [id] && canvas.joinLines == 2, "the reveal brings both joins into view")
        let fragment = try #require(canvas.itemFragments.first { $0.display.item.id == id })
        #expect(fragment.rect.minY >= canvas.trackClip.frame.minY - 0.5 && fragment.rect.maxY <= canvas.trackClip.frame.maxY + 0.5,
                "\(fragment.rect) in \(canvas.trackClip.frame)")
        #expect(canvas.itemAXElements[id] != nil, "still in VoiceOver's tree")
    }

    /// L8: at a zoom where the view spans under a second, revealing a collapsed item from VoiceOver keeps the item in view
    /// and in VoiceOver's tree: the lead-in before it never exceeds the view.
    @Test func revealingACollapsedItemAtHighZoomKeepsItInView() throws {
        var project = try project()
        let sound = ClipEffect(id: "l8-sound", clipId: "clip-1", kind: .sound, start: 13, end: 15,
                               sound: .init(source: .bundled, id: "pop", durationSeconds: 16, title: "Pop", license: "cc0"))
        project.clipEffects = [sound]
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let id = TimelineItemID.effect(sound.id)
        let display = try #require(canvas.content.items.first { $0.item.id == id })
        let start: Double = try #require(display.ranges.first).start
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: 1_200, origin: start + 0.5, width: canvas.viewport.width))
        #expect(canvas.viewport.width / 1_200 < 1 && canvas.trackRows[TimelineItemLane.sounds.index].height == 10)
        let element = try #require(canvas.itemAXElements[id])
        #expect(element.accessibilityPerformIncrement())
        canvas.apply()
        #expect(model.timelineItemSelection == [id])
        let fragment = canvas.itemFragments.first { $0.display.item.id == id }
        #expect(fragment != nil, "the revealed sound stays in view: \(canvas.viewport.visible)")
        #expect(canvas.itemAXElements[id] != nil, "still in VoiceOver's tree")
    }

    /// L6: a reflow that moves the focused join control out of the tracks hands focus to the timeline, as a removal does
    /// (K7), never to another control.
    @Test func aJoinControlAReflowHidesHandsFocusToTheTimeline() throws {
        var project = try project()
        let parts = [ClipPart(id: "p1", startWordId: "t10", endWordId: "t29"),
                     ClipPart(id: "p2", startWordId: "t30", endWordId: "t30", audioOffsetSeconds: -0.4),
                     ClipPart(id: "p3", startWordId: "t31", endWordId: "t50", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t50", parts: parts, kind: .story)
        project.edits = ProjectEdits(clips: [clip], activeClipId: clip.id)
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let joins = canvas.content.joins.sorted { $0.pictureTime < $1.pictureTime }
        #expect(joins.count == 2)
        func buttons() -> [NSButton] {
            (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSButton }.filter { $0 !== canvas.allTracksToggle }
        }
        func view(_ origin: Double) {
            canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: 30, origin: origin, width: canvas.viewport.width))
        }
        // With both joins in view they crowd onto two lines; the tracks end just past the first line.
        view(joins[0].pictureTime - 0.5)
        #expect(canvas.joinLines == 2)
        let row = try #require(canvas.joinRow)
        let firstLine: CGFloat = row.y - canvas.rulerRow.maxY + 1 + CGFloat(TimelineGraphics.minimumHitTarget)
        let chrome: CGFloat = canvas.bounds.height - canvas.trackClip.frame.height
        window.setContentSize(NSSize(width: 1056, height: firstLine + 0.5 + chrome))
        canvas.layout()
        // Part 3 alone in view, on the first line, focused.
        view(joins[0].pictureTime + 0.05)
        let third = try #require(buttons().first { $0.accessibilityLabel()?.hasSuffix("Part 3") == true })
        #expect(buttons().count == 1 && !third.isHidden)
        #expect(window.makeFirstResponder(third) && window.firstResponder === third)
        // Panning back brings Part 2 in ahead of it, which moves Part 3 to the second line, out of the tracks.
        view(joins[0].pictureTime - 0.5)
        #expect(third.isHidden && third.superview != nil, "Part 3 keeps its control, hidden")
        #expect(window.firstResponder === canvas, "focus goes back to the timeline, not \(String(describing: window.firstResponder))")
    }

    /// L3: where lane y runs against device y with a fractional translation, as a lane draws, the zero line fills whole
    /// device pixel rows.
    @Test func theZeroLineFillsWholeRowsInAFlippedContext() throws {
        let width = 8, height = 56
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Lane y 0 at device y 55.25, lane y growing against device y (d = -1.25), as in a bitmap or layer context.
        context.translateBy(x: 0, y: 0.75)
        context.scaleBy(x: 1.25, y: 1.25)
        let device = TimelineAudioLane.device(context)
        let line = TimelineAudioLane.zeroLine(height: 44, device: device)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: line.y, width: CGFloat(width), height: line.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let rows: [Int] = (0..<height).map { Int(bytes[$0 * width * 4 + 4 * 4]) }
        #expect(rows.allSatisfy { $0 == 0 || $0 == 255 }, "no blended rows: \(rows.filter { $0 != 0 })")
        #expect(rows.filter { $0 == 255 }.count == 1, "one whole row at 1.25x")
    }

    /// K9: in a lane too narrow for a join's full text, its control shows the longest text that fits and never runs past
    /// the lane.
    @Test func aNarrowLaneShowsTheLongestJoinTextThatFits() throws {
        var project = try project()
        let parts = [ClipPart(id: "p1", startWordId: "t10", endWordId: "t29"),
                     ClipPart(id: "p2", startWordId: "t30", endWordId: "t50", transition: .dipBlack, transitionSeconds: 0.6, audioOffsetSeconds: -0.2)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t50", parts: parts, kind: .story)
        project.edits = ProjectEdits(clips: [clip], activeClipId: clip.id)
        let model = editor(try app(), project: project)
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layout()
        let join = try #require(canvas.content.joins.first)
        let speech = TimelineSpeech.localized
        let texts = [join.rowLabel(speech), join.label(speech), join.minimalLabel(speech)]
        var shown: Set<String> = []
        for width in stride(from: 180.0, through: 700, by: 20) {
            window.setContentSize(NSSize(width: width, height: TimelineMetrics.height))
            canvas.layout()
            let lane = Double(canvas.bounds.width - canvas.headerWidth)
            canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: 30, origin: join.pictureTime - lane / 60, width: lane))
            let button = try #require((canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSButton }.first { $0 !== canvas.allTracksToggle })
            #expect(button.frame.minX >= canvas.headerWidth - 0.5 && button.frame.maxX <= canvas.bounds.width + 0.5, "\(width): \(button.frame)")
            let title = button.title
            let fitting = texts.firstIndex { text in
                button.title = text
                return max(Double(button.fittingSize.width), TimelineGraphics.minimumHitTarget) <= lane
            }
            button.title = title
            #expect(title == texts[fitting ?? texts.count - 1], "\(width): \(title)")
            shown.insert(title)
        }
        #expect(shown.count == 3, "the sweep shows every text: \(shown)")
    }

    /// K1: the dissolve into Part 4 runs under the part titles beside it, never over them.
    @Test func transitionRampsRunUnderThePartTitles() throws {
        var project = try project()
        let parts = [ClipPart(id: "p1", startWordId: "t10", endWordId: "t15"),
                     ClipPart(id: "p2", startWordId: "t20", endWordId: "t26", audioOffsetSeconds: -0.4),
                     ClipPart(id: "p3", startWordId: "t30", endWordId: "t30", audioOffsetSeconds: 0.3),
                     ClipPart(id: "p4", startWordId: "t40", endWordId: "t46", transition: .dissolve, transitionSeconds: 0.5)]
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t46", parts: parts, kind: .story)
        project.edits = ProjectEdits(cutWordIds: ["t23"], clips: [clip], activeClipId: clip.id)
        let model = editor(try app(), project: project)
        let canvas = TimelineCanvasView(model: model)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1440, height: 260), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        defer { window.close(); canvas.tearDown(); model.close() }
        canvas.renderContent()
        canvas.layoutSubtreeIfNeeded()
        // Close in on the dissolve into Part 4, so its ramps span that part's title.
        let dissolve = try #require(canvas.content.joins.first { $0.position == 3 })
        canvas.auditViewport(TimelineViewport(axis: .edited, ptPerSecond: 120, origin: dissolve.pictureTime - 2, width: canvas.viewport.width))
        let video = canvas.video
        let marks = video.marks
        let ramp = try #require(marks.ramps.first)
        _ = try bitmap(video)
        let crossed = video.partTitles.filter { $0.minX < ramp.upper && $0.maxX > ramp.lower }
        #expect(!crossed.isEmpty, "the dissolve reaches a part title: \(video.partTitles) \(ramp)")
        let with = try bitmap(video)
        video.marks = TimelineLaneMarks(hatches: marks.hatches)
        let without = try bitmap(video)
        video.marks = marks
        let scale = CGFloat(with.pixelsWide) / video.bounds.width
        for title in crossed {
            let inside = title.insetBy(dx: 1, dy: 1)
            var change = 0.0
            for x in Int(inside.minX * scale)..<Int(inside.maxX * scale) {
                for y in Int(inside.minY * scale)..<Int(inside.maxY * scale) {
                    let a = try #require(with.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)), b = try #require(without.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    change = max(change, abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
                }
            }
            // Under the 70% backing a ramp shows at most 30% of its contrast; drawn over it, it shows in full.
            #expect(change <= 0.35, "\(title): \(change)")
        }
    }

    /// K6 and K11: at fractional scales and translations a seam's rules and coral fill whole device pixels, and the coral
    /// keeps 3:1 against its rules as painted (G14).
    @Test(arguments: [(1.25, 0.3), (1.5, 0.0), (2.0, 0.25), (1.0, 0.5)])
    func seamsFillWholeDevicePixels(_ scale: Double, _ shift: Double) throws {
        let width = 96, height = 8
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: CGFloat(shift), y: 0)
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            _ = TimelineAudioLane.drawEditedSeams(([30.3], []), height: CGFloat(height) / CGFloat(scale), in: context)
        }
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let row = (0..<width).map { x in (0..<3).map { Int(bytes[(height / 2) * width * 4 + x * 4 + $0]) } }
        let colours = Set(row.map { $0.map(String.init).joined(separator: ",") })
        #expect(colours.count == 3, "lane, rule and coral only: \(colours)")
        let painted = row.filter { $0 != [0, 0, 0] }
        let coral = try #require(painted.max { $0[0] - $0[2] < $1[0] - $1[2] }), rule = try #require(painted.first { $0 != coral })
        #expect(try contrast(coral, rule) >= 3)
    }

    /// K11: the needle and the range brackets keep 3:1 against their halos as the overlay paints them, light and dark.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func halosContrastWithTheirInk(_ appearance: NSAppearance.Name) throws {
        let model = editor(try app(), project: try project())
        let (canvas, window) = windowed(model)
        defer { window.close(); canvas.tearDown(); model.close() }
        window.appearance = NSAppearance(named: appearance)
        canvas.renderContent()
        canvas.layout()
        canvas.overlay.viewDidChangeEffectiveAppearance()
        let overlay = canvas.overlay
        #expect(try contrast(components(overlay.line.backgroundColor), components(overlay.lineHalo.backgroundColor)) >= 3)
        #expect(try contrast(components(overlay.brackets.strokeColor), components(overlay.bracketHalo.strokeColor)) >= 3)
    }

    private func components(_ color: CGColor?) throws -> [Int] {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let parts = try #require(color?.converted(to: space, intent: .defaultIntent, options: nil)?.components)
        return parts.prefix(3).map { Int(($0 * 255).rounded()) }
    }

    /// WCAG contrast between two 8-bit sRGB colours.
    private func contrast(_ a: [Int], _ b: [Int]) throws -> Double {
        func luminance(_ rgb: [Int]) -> Double {
            let linear = rgb.map { value -> Double in
                let c = Double(value) / 255
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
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
