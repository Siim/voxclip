#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// Settings for an editor in a temporary data folder: nothing loads or saves.
private actor PrecisionTestSettings: SettingsStore {
    func load() async throws -> SettingsDocument { SettingsDocument(values: ["update.autoCheck": .bool(false)]) }
    func save(_ settings: SettingsDocument) async throws {}
    func flush() async throws {}
}

/// A preview whose playback times the test reports. `whileSeeking` are times from playback before
/// the seek: one arrives as the seek starts and the rest just before it lands.
@MainActor private final class ReportingPreview: PreviewEngine {
    /// Drives `events` so the test can wait until `EditorModel`'s event loop has processed every event sent so far.
    @MainActor private final class EventPump {
        private var queued: [PreviewEvent] = []
        private var consumer: CheckedContinuation<PreviewEvent?, Never>?
        private var drainWaiters: [(id: UUID, resume: (Bool) -> Void)] = []
        private var closed = false

        var isDrained: Bool { closed || (consumer != nil && queued.isEmpty) }

        func send(_ event: PreviewEvent) {
            guard !closed else { return }
            if let consumer {
                self.consumer = nil
                consumer.resume(returning: event)
            } else {
                queued.append(event)
            }
        }

        func next() async -> PreviewEvent? {
            if Task.isCancelled {
                finish()
                return nil
            }
            if !queued.isEmpty { return queued.removeFirst() }
            if closed {
                resumeDrainWaiters(true)
                return nil
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if closed {
                        continuation.resume(returning: nil)
                    } else if !queued.isEmpty {
                        continuation.resume(returning: queued.removeFirst())
                    } else {
                        consumer = continuation
                        resumeDrainWaiters(true)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finish() }
            }
        }

        func waitUntilDrained(timeout: Duration = .seconds(5)) async -> Bool {
            if isDrained { return true }
            let id = UUID()
            let timer = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.finishDrainWaiter(id: id, drained: false)
            }
            defer { timer.cancel() }
            return await withCheckedContinuation { continuation in
                if isDrained {
                    continuation.resume(returning: true)
                    return
                }
                drainWaiters.append((id, { continuation.resume(returning: $0) }))
            }
        }

        func finish() {
            guard !closed else { return }
            closed = true
            queued.removeAll()
            let consumer = self.consumer
            self.consumer = nil
            consumer?.resume(returning: nil)
            resumeDrainWaiters(true)
        }

        private func resumeDrainWaiters(_ drained: Bool) {
            guard !drainWaiters.isEmpty else { return }
            let waiters = drainWaiters
            drainWaiters.removeAll()
            for waiter in waiters { waiter.resume(drained) }
        }

        private func finishDrainWaiter(id: UUID, drained: Bool) {
            guard let index = drainWaiters.firstIndex(where: { $0.id == id }) else { return }
            let waiter = drainWaiters.remove(at: index)
            waiter.resume(drained)
        }
    }

    let events: AsyncStream<PreviewEvent>
    private let pump: EventPump
    private(set) var isPlaying = false
    private(set) var editedTime = 0.0
    private(set) var pauses = 0
    private(set) var seeks = 0
    private(set) var completedSeeks = 0
    private var seekWaiters: [(id: UUID, target: Int, resume: (Bool) -> Void)] = []
    var whileSeeking: [Double] = []
    var timeline: RenderTimeline?

    init() {
        let pump = EventPump()
        self.pump = pump
        self.events = AsyncStream(unfolding: { await pump.next() })
    }

    func load(_ request: RenderRequest) async throws {}
    func update(_ request: RenderRequest) async throws {}

    func seek(to editedTime: Double, exact: Bool) async throws {
        seeks += 1
        let stale = whileSeeking
        if let first = stale.first {
            report(first)
            _ = await pump.waitUntilDrained()
        }
        for _ in 0..<50 { await Task.yield() }
        for time in stale.dropFirst() { report(time) }
        self.editedTime = editedTime
        completedSeeks += 1
        pump.send(.time(edited: editedTime, source: timeline?.sourceTime(editedTime) ?? editedTime))
        resumeSeekWaiters()
    }

    func waitForSeek(_ target: Int, timeout: Duration = .seconds(5)) async -> Bool {
        if completedSeeks >= target && seeks == completedSeeks { return true }
        let id = UUID()
        let timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.finishSeekWaiter(id: id, completed: false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            if completedSeeks >= target && seeks == completedSeeks {
                continuation.resume(returning: true)
                return
            }
            seekWaiters.append((id, target, { continuation.resume(returning: $0) }))
        }
    }

    func waitForEvents(timeout: Duration = .seconds(5)) async -> Bool {
        await pump.waitUntilDrained(timeout: timeout)
    }

    /// Playback reached `source`.
    func report(_ source: Double) { pump.send(.time(edited: timeline?.mapTime(source) ?? source, source: source)) }
    /// Playback reached `edited` on the output clock, the take time the plan plays there.
    func reportEdited(_ edited: Double) { pump.send(.time(edited: edited, source: timeline?.sourceTime(edited) ?? edited)) }
    func play() { isPlaying = true; pump.send(.playing(true)) }
    func pause() { pauses += 1; isPlaying = false; pump.send(.playing(false)) }
    func close() {
        pump.finish()
        let waiters = seekWaiters
        seekWaiters.removeAll()
        for waiter in waiters { waiter.resume(false) }
    }

    private func resumeSeekWaiters() {
        guard seeks == completedSeeks, !seekWaiters.isEmpty else { return }
        var remaining: [(id: UUID, target: Int, resume: (Bool) -> Void)] = []
        for waiter in seekWaiters {
            if completedSeeks >= waiter.target { waiter.resume(true) }
            else { remaining.append(waiter) }
        }
        seekWaiters = remaining
    }

    private func finishSeekWaiter(id: UUID, completed: Bool) {
        guard let index = seekWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = seekWaiters.remove(at: index)
        waiter.resume(completed)
    }
}

/// Exact timeline positions and ranges (issue #41, step 1): frame and word-boundary steps of the
/// playhead, ruler scrubbing, the exact range with Snapping off, I and O on the timeline, the
/// edit bar's range actions and A1's word ticks. No window is shown; each test has its own data folder.
@Suite("Timeline precision", .serialized, .offlineFixtures)
@MainActor struct TimelinePrecisionTests {
    // MARK: Frame and word-boundary steps

    @Test(arguments: [TimelineAxis.edited, .source]) func commaAndPeriodStepThePlayheadOneFrameWithNothingSelected(_ axis: TimelineAxis) async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = axis == .source
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        let start = axis == .source ? 12.0 : 2.0
        model.seekTimeline(start, on: axis); await settle()
        canvas.keyDown(with: try key(47, "."))
        await settle()
        #expect(abs(model.timelinePlayhead(on: axis) - (start + 1.0 / 30)) < 1e-6, "One frame of the 30 fps take later")
        canvas.keyDown(with: try key(43, ",")); await settle()
        canvas.keyDown(with: try key(43, ",")); await settle()
        #expect(abs(model.timelinePlayhead(on: axis) - (start - 1.0 / 30)) < 1e-6, "Two frames earlier")
        #expect(model.selectedWordIDs.isEmpty && model.timelineItemSelection.isEmpty)
        #expect(model.undoSteps == 0 && !model.document.isDocumentEdited)
    }

    @Test func shiftCommaAndPeriodJumpToWordBoundariesAndSkipFoldedWordsOnEdited() async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        model.seekTimeline(12.5, on: .source); await settle()
        canvas.keyDown(with: try key(47, ".", shift: true)); await settle()
        #expect(abs(model.sourceTime - 12.8) < 1e-6, "The end of the word under the playhead")
        canvas.keyDown(with: try key(47, ".", shift: true)); await settle()
        #expect(abs(model.sourceTime - 13) < 1e-6, "The next word's start")
        canvas.keyDown(with: try key(43, ",", shift: true)); await settle()
        #expect(abs(model.sourceTime - 12.8) < 1e-6)
        model.showsCuts = false; canvas.renderContent()
        model.seekTimeline(model.timelineTime(source: 13, on: .edited), on: .edited); await settle()
        canvas.keyDown(with: try key(47, ".", shift: true)); await settle()
        canvas.keyDown(with: try key(47, ".", shift: true)); await settle()
        #expect(abs(model.timelinePlayhead(on: .edited) - model.timelineTime(source: 16, on: .edited)) < 1e-6,
                "Edited skips the two folded words: 13.8, then word 16's start")
        #expect(model.undoSteps == 0)
    }

    @Test func withAnItemSelectedCommaAndPeriodStillNudgeTheItem() async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.sourceTime = 18.5
        try model.addTimelineTitle("Title")
        let title = try #require(model.project.clipEffects.first)
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        model.seekTimeline(12, on: .source); await settle()
        let playhead = model.timelinePlayhead(on: model.timelineAxis)
        model.selectTimelineItems([.effect(title.id)])
        canvas.keyDown(with: try key(47, ".")); await settle()
        let moved = try #require(model.project.clipEffects.first)
        #expect(abs(moved.start - (title.start + 1.0 / 30)) < 1e-3)
        #expect(model.timelinePlayhead(on: model.timelineAxis) == playhead)
    }

    // MARK: Ruler

    @Test(arguments: [TimelineAxis.edited, .source]) func aRulerDragScrubsThePlayheadAndSelectsNothing(_ axis: TimelineAxis) async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = axis == .source
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        model.selectedWordIDs = ["t20", "t21"]
        let y = TimelineMetrics.ruler.y + 12
        func p(_ source: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(model.timelineTime(source: source, on: axis)), y: y) }
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(12.4), in: canvas)); await settle()
        #expect(abs(model.sourceTime - 12.4) < 1e-3)
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(17.3), in: canvas)); await settle()
        #expect(abs(model.sourceTime - 17.3) < 1e-3, "The playhead follows the pointer, not a word edge")
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(17.3), in: canvas)); await settle()
        #expect(model.selectedWordIDs == ["t20", "t21"] && model.askClaudeTimeRange == nil, "A scrub keeps the selection it found")
        #expect(model.undoSteps == 0 && !model.document.isDocumentEdited)
    }

    /// Clip 1 plays 0.1 s before word 10 (from 9.9 s) and 0.1 s after word 29 (to 29.9 s): 18 s on Edited with words 14
    /// and 15 cut. A frame step, a ruler scrub, I and O and an exact range reach those frames as the render plan maps
    /// them; a word drag over the lead-in still selects word 10.
    @Test func onEditedExactTimeReachesTheClipsLeadInAndTail() async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = false
        #expect(abs(model.duration - 18) < 1e-6 && abs(model.timelineTime(source: 10, on: .edited) - 0.1) < 1e-6)
        // Frame steps from word 10's start into the lead-in, to the clip's first frame.
        model.seek(source: 10); await settle()
        model.stepTimelineFrame(-1); await settle()
        #expect(abs(model.timelinePlayhead(on: .edited) - 2.0 / 30) < 1e-6 && abs(model.sourceTime - (9.9 + 2.0 / 30)) < 1e-6, "\(model.sourceTime)")
        model.stepTimelineFrame(-1); await settle()
        model.stepTimelineFrame(-1); await settle()
        #expect(abs(model.timelinePlayhead(on: .edited)) < 1e-6 && abs(model.sourceTime - 9.9) < 1e-6, "\(model.sourceTime)")
        // I there marks In at 9.9 s; Out defaults to the scope's last frame, 29.9 s.
        model.setTimelineRangeEdge(start: true)
        var range = try #require(model.timelineRange)
        #expect(abs(range.start * 30 - 297) < 0.01 && abs(range.end * 30 - 897) < 0.01, "\(range)")
        // Frame steps from word 29's end into the tail, to the clip's last frame.
        model.clearTimelineRange()
        model.seek(source: 29.8); await settle()
        for _ in 0..<3 { model.stepTimelineFrame(1); await settle() }
        #expect(abs(model.timelinePlayhead(on: .edited) - 18) < 1e-6 && abs(model.sourceTime - 29.9) < 1e-6, "\(model.sourceTime)")
        // An exact range across the lead-in and one across the tail.
        model.timelineSnapping = false
        range = try #require(model.setTimelineRange(from: 0, to: 0.5, on: .edited).flatMap { _ in model.timelineRange })
        #expect(abs(range.start * 30 - 297) < 0.01 && abs(range.end * 30 - 312) < 0.01, "\(range)")
        range = try #require(model.setTimelineRange(from: 17.5, to: 18, on: .edited).flatMap { _ in model.timelineRange })
        #expect(abs(range.start * 30 - 882) < 0.01 && abs(range.end * 30 - 897) < 0.01, "\(range)")
        // A word drag keeps its word clamp.
        model.clearTimelineRange()
        _ = model.selectTimeline(from: 0, to: 0.5, on: .edited, snap: true)
        #expect(model.selectedWordIDs == ["t10"])
        // A ruler scrub from 2 s (a press within 12 pt of In grabs its bracket) into the lead-in.
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        func p(_ edited: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(edited), y: TimelineMetrics.ruler.y + 12) }
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(2), in: canvas)); await settle()
        #expect(abs(model.sourceTime - 11.9) < 0.02, "\(model.sourceTime)")
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(0.05), in: canvas)); await settle()
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(0.05), in: canvas)); await settle()
        #expect(abs(model.sourceTime - 9.95) < 0.02, "\(model.sourceTime)")
    }

    @Test func theRulerDrawsHalfSecondTicksBetweenTheSeconds() throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        canvas.auditViewport(.init(axis: .source, ptPerSecond: 20, origin: 10, width: canvas.viewport.width))
        canvas.ruler.layer?.displayIfNeeded()
        let bitmap = try DebugTimeline.sRGBBitmap(of: canvas.ruler)
        let scale = CGFloat(bitmap.pixelsWide) / canvas.ruler.bounds.width
        func pixel(_ time: Double, _ y: CGFloat) -> [Double] {
            DebugTimeline.pixel(bitmap, x: Int((canvas.headerWidth + canvas.viewport.x(time) + 0.5) * scale), y: Int(y * scale))
        }
        let tick = try DebugTimeline.swatch("timeline.tick", over: "bg.window"), ground = try DebugTimeline.swatch("bg.window")
        func near(_ a: [Double], _ b: [Double]) -> Bool { a.count == 3 && zip(a, b).allSatisfy { abs($0 - $1) < 3.0 / 255 } }
        #expect(near(pixel(12.5, 20.5), tick), "A 3 pt tick at 12.5 s")
        #expect(near(pixel(12.5, 17.5), ground), "Half as tall as the 6 pt second ticks")
        #expect(near(pixel(13, 17.5), tick))
    }

    // MARK: Exact range

    @Test(arguments: [TimelineAxis.edited, .source]) func snappingOffKeepsAFrameRoundedRangeAndSelectsTheWordsWhollyInside(_ axis: TimelineAxis) throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = axis == .source
        model.timelineSnapping = false
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        let y = TimelineMetrics.audio.y + 12
        func p(_ source: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(model.timelineTime(source: source, on: axis)), y: y) }
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(17.06), in: canvas))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(12.84), in: canvas))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(12.84), in: canvas))
        let range = try #require(model.timelineRange)
        // 12.84 s and 17.06 s fall on frames 385.2 and 511.8 of 30 fps: the nearest frames are 385 and 512.
        #expect(range.recording == nil)
        #expect(abs(range.start * 30 - 385) < 0.01 && abs(range.end * 30 - 512) < 0.01, "\(range)")
        #expect(model.selectedWordIDs == Set((13...16).map { "t\($0)" }), "Word 17 ends at 17.8, outside the range")
        let shown = try #require(canvas.content.selection)
        #expect(abs(shown.lowerBound - model.timelineTime(source: 385.0 / 30, on: axis)) < 1e-6)
        #expect(abs(shown.upperBound - model.timelineTime(source: 512.0 / 30, on: axis)) < 1e-6, "The band is the range, not the words")
        #expect(canvas.ruler.state.selection == shown)
        let wash = canvas.overlay.wash.frame
        #expect(!canvas.overlay.wash.isHidden && abs(wash.minX - canvas.viewport.x(shown.lowerBound)) < 0.001)
        #expect(model.timelineRangeReadout == "4.23\u{00A0}s · 0:12.83\u{2013}0:17.07")
        #expect(model.askClaudeTimeRange == 385.0 / 30...512.0 / 30)
        #expect(!model.timelineCanCut && model.undoSteps == 0 && !model.document.isDocumentEdited)
    }

    @Test func optionDragKeepsARangeWithSnappingOnAndAPlainDragStillSelectsWords() throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        let y = TimelineMetrics.audio.y + 12
        func p(_ source: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(source), y: y) }
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(20.3), in: canvas, flags: .option))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(20.9), in: canvas, flags: .option))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(20.9), in: canvas, flags: .option))
        let range = try #require(model.timelineRange)
        #expect(abs(range.start - 0.3 - 20) < 1e-6 && abs(range.end - 20.9) < 1e-6)
        #expect(model.selectedWordIDs.isEmpty, "No word is wholly inside a breath-sized range")
        // A plain drag snaps to words and drops the range.
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(12.1), in: canvas))
        #expect(model.timelineRange == nil)
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(13.7), in: canvas))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(13.7), in: canvas))
        #expect(model.timelineRange == nil && model.selectedWordIDs == ["t12", "t13"])
    }

    @Test func rangesWordsAndItemsReplaceEachOtherAndEscapeClearsTheRange() async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        model.sourceTime = 25
        try model.addTimelineTitle("Title")
        let title = try #require(model.project.clipEffects.first)
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        _ = model.setTimelineRange(from: 11.5, to: 13.9, on: .source)
        #expect(model.timelineRange != nil && model.selectedWordIDs == ["t12", "t13"])
        model.selectTimelineItems([.effect(title.id)])
        #expect(model.timelineRange == nil && model.selectedWordIDs.isEmpty, "An item selection replaces the range")
        _ = model.setTimelineRange(from: 11.5, to: 13.9, on: .source)
        #expect(model.timelineItemSelection.isEmpty, "A range replaces the item selection")
        model.selectedWordIDs = ["t20"]
        #expect(model.timelineRange == nil, "A word selection replaces the range")
        _ = model.setTimelineRange(from: 11.5, to: 13.9, on: .source)
        #expect(canvas.interaction.key(53, shift: false))
        #expect(model.timelineRange == nil && model.selectedWordIDs.isEmpty && model.askClaudeTimeRange == nil)
        #expect(!canvas.interaction.key(53, shift: false), "Esc with nothing left passes on")
        #expect(model.undoSteps == 1, "Only the title is an undo step")
    }

    @Test func shiftClickExtendsByFrameWithSnappingOffAndByWordWithItOn() throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        let y = TimelineMetrics.audio.y + 12
        func p(_ source: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(source), y: y) }
        model.timelineSnapping = false
        _ = model.setTimelineRange(from: 12.4, to: 13.5, on: .source)
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(16.42), in: canvas, flags: .shift))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(16.42), in: canvas, flags: .shift))
        let range = try #require(model.timelineRange)
        #expect(abs(range.start - 12.4) < 1e-6 && abs(range.end * 30 - 493) < 0.01, "\(range)")
        #expect(model.selectedWordIDs == ["t13", "t14", "t15"])
        model.timelineSnapping = true
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(18.7), in: canvas, flags: .shift))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(18.7), in: canvas, flags: .shift))
        #expect(model.timelineRange == nil)
        #expect(model.selectedWordIDs == Set((12...18).map { "t\($0)" }), "Word grain: In snaps to word 12's start, Out to word 18's end")
        #expect(model.undoSteps == 0)
    }

    @Test func shiftDragStillSelectsSnappedWordsWhenARangeIsSet() throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        let y = TimelineMetrics.audio.y + 12
        func p(_ source: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(source), y: y) }
        model.timelineSnapping = false
        _ = model.setTimelineRange(from: 12.4, to: 13.5, on: .source)
        // The press alone changes nothing yet: on release it would extend.
        canvas.mouseDown(with: try mouse(.leftMouseDown, p(16.05), in: canvas, flags: .shift))
        #expect(model.timelineRange != nil)
        // Moved 3 pt it is the ⇧-drag: words from the press, snapped by ⇧ although Snapping is off.
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(17.5), in: canvas, flags: .shift))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(18.75), in: canvas, flags: .shift))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(18.75), in: canvas, flags: .shift))
        #expect(model.timelineRange == nil)
        #expect(model.selectedWordIDs == ["t16", "t17", "t18"], "\(model.selectedWordIDs.sorted())")
        #expect(model.undoSteps == 0)
    }

    @Test func severalRecordingsKeepTheRangeInTheRecordingItBeganIn() throws {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")))
        project.edits.clips = []; project.edits.activeClipId = nil
        let app = try app(), model = editor(app, project: project)
        defer { model.close() }
        model.showsCuts = true
        model.timelineSnapping = false
        let clock = try #require(model.recordingClock)
        let second = try #require(clock.regions.last)
        let offset = Double(second.offsetSamples) / Double(clock.sampleRate)
        _ = model.setTimelineRange(from: offset + 0.2, to: offset - 2, on: .source)
        let range = try #require(model.timelineRange)
        #expect(range.recording == second.key && range.start == 0 && abs(range.end - 0.2) < 1e-6, "\(range)")
        let source = try #require(model.timelineRangeSource)
        #expect(abs(source.lowerBound - offset) < 1e-6 && abs(source.upperBound - offset - 0.2) < 1e-6)
    }

    // MARK: I and O

    @Test func iAndOOnTheTimelineSetTheRangeAtThePlayheadAndTheTranscriptKeepsClipEdges() async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        let clip = try #require(model.activeClip)
        model.seekTimeline(12.34, on: .source); await settle()
        canvas.keyDown(with: try key(34, "i")); await settle()
        var range = try #require(model.timelineRange)
        let scopeEnd = try #require(model.scopeSourceRange).upperBound
        #expect(abs(range.start * 30 - 370) < 0.01 && abs(range.end * 30 - (scopeEnd * 30).rounded()) < 0.01, "Out defaults to the scope's end: \(range)")
        model.seekTimeline(15.5, on: .source); await settle()
        canvas.keyDown(with: try key(31, "o")); await settle()
        range = try #require(model.timelineRange)
        #expect(abs(range.end - 15.5) < 1e-6 && abs(range.start * 30 - 370) < 0.01)
        #expect(model.activeClip == clip && model.undoSteps == 0, "The clip's edges stay where they were")
        // In the transcript I still sets the clip's start at the caret.
        model.selectedWordIDs = ["t12"]
        #expect(model.timelineRange == nil)
        model.transport("i")
        #expect(model.activeClip?.startWordId == "t12")
    }

    /// I with no range in a story clip: Out defaults to the end of the playhead's own part, never to the start of the
    /// part that plays after it. Reordered, words 20–29 (19.9–29.9 s, 0–10) play before words 10–13 (9.9–13.9 s, 10–14);
    /// in source order, words 10–13 (0–4) play before words 20–29 (4–14).
    @Test(arguments: [TimelineAxis.edited, .source]) func iInAStoryPartEndsTheRangeAtThatPartsEnd(_ axis: TimelineAxis) async throws {
        func story(_ parts: [ClipPart]) throws -> EditorModel {
            var fixture = try project()
            let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t29", parts: parts)
            fixture.edits.clips = [clip]; fixture.edits.activeClipId = clip.id
            let model = editor(try app(), project: fixture)
            model.showsCuts = axis == .source
            return model
        }
        let late = ClipPart(id: "late", startWordId: "t20", endWordId: "t29"), early = ClipPart(id: "early", startWordId: "t10", endWordId: "t13")
        let reordered = try story([late, early])
        defer { reordered.close() }
        #expect(reordered.storyTimeline != nil && abs(reordered.timelineLength(on: axis) - 14) < 1e-6)
        reordered.seekTimeline(5, on: axis); await settle()
        reordered.setTimelineRangeEdge(start: true)
        var range = try #require(reordered.timelineRange, "I in the first output part marks a range")
        #expect(abs(range.start * 30 - 747) < 0.01 && abs(range.end * 30 - 897) < 0.01, "\(range)")
        #expect(reordered.selectedWordIDs == Set((25...29).map { "t\($0)" }))
        // At the seam the playhead shows the next part's first frame: I there ends at that part's end.
        reordered.clearTimelineRange()
        reordered.seekTimeline(10, on: axis); await settle()
        reordered.setTimelineRangeEdge(start: true)
        range = try #require(reordered.timelineRange, "I at the seam marks a range")
        #expect(abs(range.start * 30 - 297) < 0.01 && abs(range.end * 30 - 417) < 0.01, "\(range)")
        #expect(reordered.selectedWordIDs == Set((10...13).map { "t\($0)" }))

        let inOrder = try story([early, late])
        defer { inOrder.close() }
        inOrder.seekTimeline(2, on: axis); await settle()
        inOrder.setTimelineRangeEdge(start: true)
        range = try #require(inOrder.timelineRange)
        #expect(abs(range.start * 30 - 357) < 0.01 && abs(range.end * 30 - 417) < 0.01, "Not over the gap to the next part: \(range)")
        #expect(inOrder.selectedWordIDs == ["t12", "t13"], "No word outside the story")
    }

    /// A story clip whose parts touch in the take and play in reverse: words 25–29 (24.9–29.9 s, Edited 0–5) before
    /// words 20–24 (19.9–24.9 s, Edited 5–10). The output's end is 24.9 s of the take, where the first part starts, so
    /// an exact seek, a frame step or End there stays at the end instead of wrapping to Edited 0.
    @Test func anExactSeekToTheEndOfAReorderedStoryWithTouchingPartsStaysAtTheEnd() async throws {
        var fixture = try project()
        let story = ClipRange(id: "story", startWordId: "t20", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t25", endWordId: "t29"), .init(id: "early", startWordId: "t20", endWordId: "t24")
        ])
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let model = editor(try app(), project: fixture)
        defer { model.close() }
        model.showsCuts = false
        let timeline = try #require(model.renderTimeline)
        #expect(model.storyTimeline != nil && abs(timeline.duration - 10) < 1e-6 && abs(timeline.mapTime(24.9)) < 1e-6, "\(model.timelinePieces.pieces)")
        func at(_ edited: Double, _ note: String) { #expect(abs(model.timelinePlayhead(on: .edited) - edited) < 1e-6, "\(note): \(model.playhead)") }
        model.seekTimeline(10, on: .edited, exact: true); await settle()
        at(10, "An exact seek to the end")
        #expect(abs(model.sourceTime - 24.9) < 1e-6, "The take time the end plays: \(model.sourceTime)")
        model.seekTimeline(7, on: .edited, exact: true); await settle()
        at(7, "A mid seek")
        #expect(abs(model.sourceTime - 21.9) < 1e-6)
        model.seekTimeline(10 - 1.0 / 30, on: .edited, exact: true); await settle()
        model.stepTimelineFrame(1); await settle()
        at(10, "A frame step onto the end")
        model.seekTimeline(3, on: .edited); await settle()
        model.seekTimelineBoundary(end: true); await settle()
        at(10, "End")
        model.seekTimelineBoundary(end: false); await settle()
        at(0, "Home")
        #expect(abs(model.sourceTime - 24.9) < 1e-6)
        // A plain click (a word-grain seek) at or past the end stays there too.
        for click in [10.0, 12] {
            model.seekTimeline(3, on: .edited); await settle()
            model.seekTimeline(click, on: .edited); await settle()
            at(10, "A click at Edited \(click)")
        }

        // Show cuts on: the Source axis runs the parts in play order, so its end is the end of words 20–24.
        model.showsCuts = true
        func both(_ edited: Double, _ note: String) {
            #expect(abs(model.playhead - edited) < 1e-6 && abs(model.timelinePlayhead(on: .source) - edited) < 1e-6,
                    "\(note): Edited \(model.playhead), Source \(model.timelinePlayhead(on: .source))")
        }
        model.seekTimeline(3, on: .source); await settle()
        model.seekTimelineBoundary(end: true); await settle()
        both(10, "End")
        model.seekTimeline(10 - 1.0 / 30, on: .source, exact: true); await settle()
        model.stepTimelineFrame(1); await settle()
        both(10, "A frame step onto the end")
        model.seekTimeline(3, on: .source); await settle()
        model.seekTimeline(10, on: .source); await settle()
        both(10, "A click at the end")
        model.seekTimelineBoundary(end: false); await settle()
        both(0, "Home")
    }

    /// A plain click at or past the end of a reordered story (words 20–29, Edited 0–10, then words 10–13, Edited 10–14)
    /// lands at the end of the output, not at the end of the part latest in the take.
    @Test func aClickPastTheEndOfAReorderedStoryLandsAtItsEnd() async throws {
        var fixture = try project()
        let story = ClipRange(id: "story", startWordId: "t10", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t20", endWordId: "t29"), .init(id: "early", startWordId: "t10", endWordId: "t13")
        ])
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let model = editor(try app(), project: fixture)
        defer { model.close() }
        model.showsCuts = false
        #expect(abs(model.duration - 14) < 1e-6)
        for click in [14.0, 20] {
            model.seekTimeline(3, on: .edited); await settle()
            model.seekTimeline(click, on: .edited); await settle()
            #expect(abs(model.timelinePlayhead(on: .edited) - 14) < 1e-6, "A click at Edited \(click): \(model.playhead)")
        }
    }

    // MARK: Range actions

    @Test func rangeActionsPlayTheRangeAndAddATitleTrimAnItemOrMakeAClipAsOrdinaryUndoSteps() async throws {
        let app = try app(), model = editor(app, project: try project()), undo = UndoManager()
        defer { model.close() }
        undo.groupsByEvent = false; model.undoManager = undo
        model.showsCuts = true
        let hint = EditorModel.timelineRangeHint
        #expect(model.timelinePlayRangeReason == hint && model.timelineAddTitleReason == hint)
        #expect(model.timelineTrimToRangeReason == hint && model.timelineMakeClipReason == hint)
        _ = model.setTimelineRange(from: 12.4, to: 17.06, on: .source)
        let out = 512.0 / 30
        // Play range plays from In and stops at Out.
        model.playTimelineRange(); await settle()
        #expect(model.previewStop == model.renderTimeline?.mapEndTime(out) && abs(model.sourceTime - 12.4) < 1e-6 && model.isPlaying)
        model.transport("k")
        // Cut range is shown but cuts nothing yet.
        #expect(!model.timelineCanCut)
        model.cutSelection()
        #expect(model.cutWordIDs == ["t14", "t15"] && model.undoSteps == 0)
        #expect(model.timelineAskClaudeReason == nil, "Chat shows the AI setup gate after opening")
        // Add title over the range, one "Add title" step.
        undo.beginUndoGrouping(); model.addTimelineTitleOverRange(); undo.endUndoGrouping()
        let title = try #require(model.project.clipEffects.first)
        #expect(abs(title.start - 12.4) < 1e-6 && title.end == out && title.text == "Title" && undo.undoActionName == "Add title")
        // Trim item to range: a second title from the playhead, trimmed to 19–20 s in one "Trim to range" step.
        model.clearTimelineRange()
        model.sourceTime = 18.5
        undo.beginUndoGrouping(); try model.addTimelineTitle("Second"); undo.endUndoGrouping()
        let second = try #require(model.project.clipEffects.first { $0.text == "Second" })
        #expect(second.start == 18.5 && second.end == 20.5)
        _ = model.setTimelineRange(from: 19, to: 20, on: .source)
        #expect(model.timelineRangeTrimTarget?.id == .effect(second.id) && model.timelineTrimToRangeReason == nil)
        let steps = model.undoSteps
        undo.beginUndoGrouping(); model.trimTimelineItemToRange(); undo.endUndoGrouping()
        let trimmed = try #require(model.project.clipEffects.first { $0.id == second.id })
        #expect(abs(trimmed.start - 19) < 1e-3 && abs(trimmed.end - 20) < 1e-3, "\(trimmed.start)–\(trimmed.end)")
        #expect(model.undoSteps == steps + 1 && undo.undoActionName == "Trim to range")
        #expect(model.timelineTrimToRangeReason == "The title already fits inside the range.")
        undo.undo()
        #expect(model.project.clipEffects.first { $0.id == second.id }.map { ($0.start, $0.end) } ?? (0, 0) == (18.5, 20.5))
        // Make clip: In snaps to word 12's start and Out to word 16's end.
        _ = model.setTimelineRange(from: 12.4, to: 17.06, on: .source)
        #expect(model.timelineMakeClipReason == nil)
        undo.beginUndoGrouping(); model.makeClip(); undo.endUndoGrouping()
        let clip = try #require(model.activeClip)
        #expect(clip.startWordId == "t12" && clip.endWordId == "t16" && undo.undoActionName == "Make clip")
    }

    @Test func aRangeInAGapMakesAClipOnlyFromAWordItReachesAndCannotTrimWithoutAnItem() throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        _ = model.setTimelineRange(from: 12.84, to: 13.02, on: .source)
        #expect(model.selectedIDs.isEmpty)
        // The range reaches into word 13. In snaps to word 13's start and Out to word 12's end; crossed, the clip is the word
        // nearest the middle.
        #expect(model.timelineRangeClipWords.map { [$0.start, $0.end] } == ["t13", "t13"])
        #expect(model.timelineMakeClipReason == nil)
        #expect(model.timelineTrimToRangeReason == "Put the range over a title, picture, sound or song to trim it.")
        #expect(model.timelinePlayRangeReason == nil && model.timelineAddTitleReason == nil)
        // A range wholly inside the pause covers no word, so Make clip says why instead of reaching for a neighbour.
        _ = model.setTimelineRange(from: 12.82, to: 12.98, on: .source)
        #expect(model.timelineRangeClipWords == nil)
        #expect(model.timelineMakeClipReason == "There are no words in this range to make a clip from.")
        let clips = model.project.edits.clips
        model.makeClip()
        #expect(model.project.edits.clips == clips && model.undoSteps == 0)
        #expect(model.timelinePlayRangeReason == nil)
    }

    /// Make clip snaps each edge to a word the range overlaps: word 21 ends at 21.2 here, so a range from 21.3 s is
    /// nearer its start than word 22's but leaves it out.
    @Test func makeClipSnapsOnlyToWordsTheRangeOverlaps() throws {
        var fixture = try project()
        fixture.transcript?.words[21].end = 21.2
        let app = try app(), model = editor(app, project: fixture)
        defer { model.close() }
        _ = model.setTimelineRange(from: 21.3, to: 22.5, on: .source)
        #expect(model.timelineRangeClipWords.map { [$0.start, $0.end] } == ["t22", "t22"])
        _ = model.setTimelineRange(from: 21.1, to: 22.5, on: .source)
        #expect(model.timelineRangeClipWords.map { [$0.start, $0.end] } == ["t21", "t22"], "Word 21's tail is in the range")
    }

    /// A shallow timeline's Edit menu has no tooltips VoiceOver reads, so each disabled range or cut edge action's
    /// reason is a line of its own under it, once for a run of actions that share it.
    @Test func theShallowEditMenuShowsTheReasonsOfItsDisabledActions() throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        func rows(_ group: Int) -> [String] {
            let actions = TimelineEditBar.menuGroups(model)[group]
            return TimelineEditBar.menuRows(actions).map { row in
                switch row {
                case .action(let index): actions[index].enabled ? actions[index].title : "(\(actions[index].title))"
                case .reason(let text): "— " + text
                }
            }
        }
        let hint = "— " + EditorModel.timelineRangeHint
        #expect(rows(0) == ["(Cut selection)"])
        #expect(rows(1) == ["(Play range)", "(\u{2726} Ask Claude)", "(Add title)", "(Trim item to range)", "(Make clip)", hint])
        #expect(rows(2) == ["(Fix cut edges)", "— Waveform still loading"], "No waveform is loaded in the test")
        // A range wholly inside the cut words 14 and 15.
        _ = model.setTimelineRange(from: 14.2, to: 15.5, on: .source)
        #expect(rows(0) == ["(Cut range)", "— " + EditorModel.timelineCutRangeReason])
        #expect(rows(1) == ["(Play range)", "— " + EditorModel.timelinePlayRangeAllCutReason, "\u{2726} Ask Claude", "Add title", "(Trim item to range)",
                            "— Put the range over a title, picture, sound or song to trim it.", "Make clip"])
    }

    @Test func editMenuCutAndRestoreSelectionAreOffWhileARangeIsSet() async throws {
        let app = try app()
        await app.shell.attachForTesting(VoxClipDocument(project: try project(), demo: true), preview: DemoPreviewEngine())
        let controller = MainWindowController(shell: app.shell)
        defer { controller.window?.close(); app.shell.editor?.close() }
        let editor = try #require(app.shell.editor)
        editor.mediaResolved = true; editor.refresh()
        let delegate = AppDelegate(model: app)
        delegate.commandWindowForTesting = controller.window
        defer { delegate.commandWindowForTesting = nil }
        func enabled(_ tag: Int) -> Bool {
            let item = NSMenuItem(title: "", action: NSSelectorFromString("performEditorCommand:"), keyEquivalent: "")
            item.tag = tag
            return delegate.validateMenuItem(item)
        }
        // Words 14 (cut) to 16: Cut Selection and Restore Selection both apply.
        editor.select("t14"); editor.select("t16", extend: true)
        #expect(enabled(1) && enabled(2))
        _ = editor.setTimelineRange(from: 13.9, to: 16.9, on: .source)
        #expect(editor.timelineRange != nil && editor.selectedWordIDs.isSuperset(of: ["t14", "t16"]), "The words stay selected under the range")
        #expect(!enabled(1) && !enabled(2), "Like the edit bar's Cut range, the menu cuts nothing from a range")
        editor.clearTimelineRange()
        editor.select("t14"); editor.select("t16", extend: true)
        #expect(enabled(1) && enabled(2))
    }

    @Test func trimToRangeReadsASongAcrossACutWhereItShows() throws {
        var fixture = try project()
        let asset = MusicAsset(file: "\(fixture.id)/music-night.wav", sha256: String(repeating: "a", count: 64), durationSeconds: 46)
        // Six seconds of song from 12 s: words 14 and 15 are cut under it, so it runs on to about 20 s of the take.
        let segment = MusicSegment(id: "song", anchorSeconds: 12, lengthSeconds: 6, songFromSeconds: 0, loop: true, fadeInSeconds: 0, fadeOutSeconds: 0)
        fixture.music = [.init(id: "song", clipId: fixture.edits.activeClipId, asset: asset, source: .file, title: "Night Drive",
                               license: .own, gainDb: -30, fadeInSeconds: 0, fadeOutSeconds: 0, startOffsetSeconds: 0, segments: [segment])]
        let app = try app(), model = editor(app, project: fixture), undo = UndoManager()
        defer { model.close() }
        undo.groupsByEvent = false; model.undoManager = undo
        func shown() throws -> ClosedRange<Double> {
            let plan = try #require(model.itemEditPlan)
            let item = try #require(TimelineItems.layout(project: model.project, plan: plan, scope: model.itemEditScope, axis: .source).items
                .first { $0.id == .music("song") })
            return try #require(item.axisIntervals.map(\.start).min())...(try #require(item.axisIntervals.map(\.end).max()))
        }
        let before = try shown()
        #expect(abs(before.lowerBound - 12) < 1e-3 && before.upperBound > 19.5, "\(before)")
        _ = model.setTimelineRange(from: 11.5, to: 19, on: .source)
        let target = try #require(model.timelineRangeTrimTarget)
        #expect(target.id == .music("song") && abs(target.span.upperBound - before.upperBound) < 1e-6)
        #expect(model.timelineTrimToRangeReason == nil, "The song runs past Out")
        undo.beginUndoGrouping(); model.trimTimelineItemToRange(); undo.endUndoGrouping()
        let after = try shown()
        #expect(abs(after.lowerBound - 12) < 1e-3 && abs(after.upperBound - 19) < 1e-3, "\(after)")
        #expect(undo.undoActionName == "Trim to range" && model.timelineTrimToRangeReason == "The music already fits inside the range.")
    }

    /// On Source a range can lie wholly inside cut words (14 and 15 here): nothing in it plays, so Play range says so
    /// and does nothing. A range reaching a kept word plays.
    @Test func playRangeIsOffWithItsReasonWhenEverythingInTheRangeIsCut() async throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        _ = model.setTimelineRange(from: 14.2, to: 15.5, on: .source)
        #expect(model.timelineRange != nil)
        #expect(model.timelinePlayRangeReason == "Everything in this range is cut, so nothing plays.")
        model.playTimelineRange(); await settle()
        #expect(model.previewStop == nil && !model.isPlaying)
        _ = model.setTimelineRange(from: 13.5, to: 14.5, on: .source)
        #expect(model.timelinePlayRangeReason == nil)
    }

    @Test func playRangeStopsAtOutEvenFromPastItAndSpaceOrASeekEndsTheStop() async throws {
        let engine = ReportingPreview(), app = try app()
        let model = EditorModel(document: VoxClipDocument(project: try project(), demo: true), app: app, preview: engine)
        defer { model.close() }
        model.showsCuts = true
        await model.start()
        engine.timeline = try #require(model.renderTimeline)
        let out = 512.0 / 30
        // Playback is past Out when Play range is pressed; times from before the seek keep coming in during it and after it.
        engine.report(20); engine.play(); try await drainEvents("playing past Out", on: engine)
        engine.whileSeeking = [20.5, 20.6]
        _ = model.setTimelineRange(from: 12.4, to: 17.06, on: .source)
        try await playTimelineRangeAndWait("play range from past Out", on: model, engine: engine)
        #expect(engine.pauses == 0 && model.previewStop == engine.timeline?.mapEndTime(out) && engine.isPlaying, "Old times past Out don't end the range")
        #expect(abs(model.sourceTime - 12.4) < 1e-6)
        engine.whileSeeking = []
        engine.report(16.9); try await drainEvents("before Out", on: engine)
        #expect(engine.isPlaying)
        engine.report(17.1); try await drainEvents("past Out", on: engine)
        #expect(engine.pauses == 1 && !engine.isPlaying && model.previewStop == nil, "Playback stops at Out")
        // Space pauses and ends the stop: after a click past Out, Space plays on.
        try await playTimelineRangeAndWait("play range before Space pause", on: model, engine: engine)
        engine.report(13); try await drainEvents("at 13 s", on: engine)
        model.transport(" "); try await drainEvents("Space pauses", on: engine)
        #expect(!engine.isPlaying && model.previewStop == nil)
        try await waitForSeek("seek to 20 s", on: engine) { model.seek(source: 20) }
        model.transport(" "); engine.report(20.1); engine.report(20.2); try await drainEvents("Space plays past Out", on: engine)
        #expect(engine.isPlaying, "No stop left from the range")
        model.transport(" "); try await drainEvents("Space pauses after Out", on: engine)
        // From before In, Space plays on past the old Out.
        try await playTimelineRangeAndWait("play range before In", on: model, engine: engine)
        model.transport(" ")
        try await waitForSeek("seek to 10 s", on: engine) { model.seek(source: 10) }
        model.transport(" "); engine.report(10.5); engine.report(17.2); try await drainEvents("Space plays past old Out", on: engine)
        #expect(engine.isPlaying)
        // A seek while the range plays ends the stop too.
        try await playTimelineRangeAndWait("play range before seek", on: model, engine: engine)
        try await waitForSeek("seek to 14 s while playing", on: engine) {
            model.seek(source: 14); engine.report(14.1); engine.report(17.3)
        }
        #expect(engine.isPlaying && model.previewStop == nil)
    }

    /// A story clip that plays words 20–29 (19.9–29.9 s, Edited 0–10) before words 10–13 (9.9–13.9 s, Edited 10–14):
    /// Play range over the end of the first part stops where that part ends on the output, though the take time
    /// playing next (9.9 s) is before Out.
    @Test func playRangeStopsAtOutOnTheEditedClockAcrossReorderedStoryParts() async throws {
        var fixture = try project()
        let story = ClipRange(id: "story", startWordId: "t10", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t20", endWordId: "t29"), .init(id: "early", startWordId: "t10", endWordId: "t13")
        ])
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let engine = ReportingPreview(), app = try app()
        let model = EditorModel(document: VoxClipDocument(project: fixture, demo: true), app: app, preview: engine)
        defer { model.close() }
        model.showsCuts = true
        await model.start()
        let timeline = try #require(model.renderTimeline, "\(String(describing: model.previewError))")
        engine.timeline = timeline
        #expect(model.storyTimeline != nil && abs(timeline.duration - 14) < 1e-6 && abs(timeline.mapTime(28) - 8.1) < 1e-6)
        model.setTimelineRange(source: 28...29.9, anchor: 28.5)
        try await playTimelineRangeAndWait("reordered story parts", on: model, engine: engine)
        #expect(engine.isPlaying && abs(model.sourceTime - 28) < 1e-6)
        engine.reportEdited(9.9); try await drainEvents("before part end", on: engine)
        #expect(engine.isPlaying)
        engine.reportEdited(10.05); try await drainEvents("past part end", on: engine)
        #expect(engine.pauses == 1 && !engine.isPlaying && model.previewStop == nil, "Playback stops at the end of the part, not in the next one")
    }

    /// In in a cut: Play range starts at the first sample the range keeps. In the story, words 20–29 play first with word
    /// 20 cut, before words 10–13; In at the part's start (19.9 s) lies in the cut, where the take maps to the end of
    /// words 10–13, which play last, past Out. On the plain clip In lies in the cut words 14 and 15.
    @Test func playRangeFromACutStartsAtTheFirstSampleTheRangeKeeps() async throws {
        var story = try project()
        let clip = ClipRange(id: "story", startWordId: "t10", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t20", endWordId: "t29"), .init(id: "early", startWordId: "t10", endWordId: "t13")
        ])
        story.edits.clips = [clip]; story.edits.activeClipId = clip.id
        story.edits.cutWordIds.append("t20")
        for (name, fixture, range) in [("story", story, 19.9...25.0), ("plain", try project(), 14.2...17.0)] {
            let engine = ReportingPreview(), app = try app()
            let model = EditorModel(document: VoxClipDocument(project: fixture, demo: true), app: app, preview: engine)
            defer { model.close() }
            model.showsCuts = true
            await model.start()
            let timeline = try #require(model.renderTimeline, "\(name): \(String(describing: model.previewError))")
            engine.timeline = timeline
            let first = try #require(model.timelinePieces.pieces(on: .source).first { $0.source.upperBound > range.lowerBound }, "\(name)")
            #expect(first.source.lowerBound > range.lowerBound + 0.5 && first.source.lowerBound < range.upperBound, "\(name): In lies in a cut: \(first)")
            model.setTimelineRange(source: range, anchor: (range.lowerBound + range.upperBound) / 2)
            #expect(model.timelinePlayRangeReason == nil, "\(name)")
            try await playTimelineRangeAndWait(name, on: model, engine: engine)
            let end = timeline.mapEndTime(range.upperBound)
            #expect(abs(engine.editedTime - first.edited.lowerBound) < 1e-6 && engine.editedTime < end, "\(name): from the first kept sample: \(engine.editedTime)")
            #expect(abs(model.sourceTime - first.source.lowerBound) < 1e-6, "\(name): \(model.sourceTime)")
            #expect(model.previewStop == end && engine.isPlaying, "\(name)")
            engine.reportEdited(end - 0.1); try await drainEvents("\(name): before Out", on: engine)
            #expect(engine.isPlaying, "\(name)")
            engine.reportEdited(end + 0.05); try await drainEvents("\(name): past Out", on: engine)
            #expect(!engine.isPlaying && model.previewStop == nil, "\(name): stops at Out")
        }
    }

    /// A story whose parts touch in the take, with every word `shift` seconds later: words 25–29 (Edited 0–5) play
    /// before words 20–24 (Edited 5–10), and the parts meet off the frame grid (24.91 s or 24.925 s) unless `shift` is 0.
    /// In at the first part's start or Out at the second part's end never rounds into the other part, so the band and
    /// Play range stay in the part the range was made in.
    @Test(arguments: [0, 0.01, 0.025]) func aRangeAtAStoryPartEdgeOffTheFrameGridStaysInThatPart(_ shift: Double) async throws {
        var fixture = try project()
        for index in fixture.transcript?.words.indices ?? 0..<0 {
            fixture.transcript?.words[index].start += shift; fixture.transcript?.words[index].end += shift
        }
        let story = ClipRange(id: "story", startWordId: "t20", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t25", endWordId: "t29"), .init(id: "early", startWordId: "t20", endWordId: "t24")
        ])
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let frame = 1.0 / 30
        let cases: [(name: String, part: Int, expected: ClosedRange<Double>, mark: (EditorModel, ReportingPreview) async throws -> Void)] = [
            ("O in the first part", 0, 0...3, { model, engine in
                try await waitForSeek("O in the first part: seek", on: engine) {
                    model.seekTimeline(3, on: .edited, exact: true)
                }
                try await waitUntil("O in the first part: playhead at 3 s") {
                    abs(model.timelinePlayhead(on: .edited) - 3) < 1e-6
                }
                model.setTimelineRangeEdge(start: false)
            }),
            ("A drag from the first part's start", 0, 0...3, { model, _ in
                model.setTimelineRange(from: 0, to: 3, on: .edited)
            }),
            ("I in the second part", 1, 8...10, { model, engine in
                try await waitForSeek("I in the second part: seek", on: engine) {
                    model.seekTimeline(8, on: .edited, exact: true)
                }
                try await waitUntil("I in the second part: playhead at 8 s") {
                    abs(model.timelinePlayhead(on: .edited) - 8) < 1e-6
                }
                model.setTimelineRangeEdge(start: true)
            }),
            ("A drag to the second part's end", 1, 8...10, { model, _ in
                model.setTimelineRange(from: 8, to: 10, on: .edited)
            })
        ]
        for (name, index, expected, mark) in cases {
            let engine = ReportingPreview(), app = try app()
            let model = EditorModel(document: VoxClipDocument(project: fixture, demo: true), app: app, preview: engine)
            defer { model.close() }
            model.showsCuts = false
            await model.start()
            let timeline = try #require(model.renderTimeline, "\(name): \(String(describing: model.previewError))")
            engine.timeline = timeline
            let parts = try #require(model.storyTimeline?.parts)
            #expect(parts.count == 2 && abs(parts[1].take.upperBound - parts[0].take.lowerBound) < 1e-6 && abs(timeline.duration - 10) < 1e-6, "\(parts)")
            try await mark(model, engine)
            let range = try #require(model.timelineRangeSource, "\(name)")
            let part = parts[index].take
            #expect(range.lowerBound >= part.lowerBound - 1e-6 && range.upperBound <= part.upperBound + 1e-6, "\(name): \(range) in \(part)")
            let band = try #require(model.timelineSelection(on: .edited), "\(name)")
            #expect(abs(band.lowerBound - expected.lowerBound) < frame && abs(band.upperBound - expected.upperBound) < frame, "\(name): band \(band)")
            try await playTimelineRangeAndWait(name, on: model, engine: engine)
            let stop = try #require(model.previewStop, "\(name)")
            #expect(abs(engine.editedTime - expected.lowerBound) < frame && abs(stop - expected.upperBound) < frame, "\(name): \(engine.editedTime)–\(stop)")
        }
    }

    /// The story above with every word 0.025 s later: words 25–29 (24.925–29.925 s, Edited 0–5) before words 20–24
    /// (19.925–24.925 s, Edited 5–10). A drag shorter than a frame at a part's end grows In back inside the part, and
    /// one at a part's start grows Out forward inside it, instead of reaching a frame into the part touching it.
    @Test(arguments: [TimelineAxis.edited, .source]) func aRangeShorterThanAFrameAtAPartsEdgeGrowsInsideThatPart(_ axis: TimelineAxis) throws {
        var fixture = try project()
        for index in fixture.transcript?.words.indices ?? 0..<0 {
            fixture.transcript?.words[index].start += 0.025; fixture.transcript?.words[index].end += 0.025
        }
        let story = ClipRange(id: "story", startWordId: "t20", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t25", endWordId: "t29"), .init(id: "early", startWordId: "t20", endWordId: "t24")
        ])
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let model = editor(try app(), project: fixture)
        defer { model.close() }
        model.showsCuts = axis == .source
        let parts = try #require(model.storyTimeline?.parts)
        #expect(parts.count == 2 && abs(parts[1].take.upperBound - 24.925) < 1e-6 && abs(parts[0].take.lowerBound - 24.925) < 1e-6, "\(parts)")
        // 24.921 → 24.925 s, the end of words 20–24: Out stays at 24.925 and In moves back to 24.8667 (frame 746).
        model.setTimelineRange(from: 10 - 0.004, to: 10, on: axis)
        var range = try #require(model.timelineRangeSource)
        #expect(abs(range.upperBound - 24.925) < 1e-6 && abs(range.lowerBound * 30 - 746) < 1e-6, "Inside words 20–24: \(range)")
        var band = try #require(model.timelineSelection(on: axis))
        #expect(band.lowerBound >= 5 && abs(band.upperBound - 10) < 1e-6, "\(band)")
        // 24.925 → 24.928 s, the start of words 25–29: In stays at 24.925 and Out moves on to 24.9667 (frame 749).
        model.setTimelineRange(from: 0, to: 0.003, on: axis)
        range = try #require(model.timelineRangeSource)
        #expect(abs(range.lowerBound - 24.925) < 1e-6 && abs(range.upperBound * 30 - 749) < 1e-6, "Inside words 25–29: \(range)")
        band = try #require(model.timelineSelection(on: axis))
        #expect(abs(band.lowerBound) < 1e-6 && band.upperBound <= 5, "\(band)")
    }

    /// Words 20–24 (19.9–24.9 s) and 25–29 (24.9–29.9 s) touch in the take; the story plays 25–29 (Edited and Show cuts
    /// 0–5) before 20–24 (5–10). A drag over the seam keeps the side it began on: from 4 to 6 the last second of words
    /// 25–29 (28.9–29.9 s), from 6 to 4 the first second of words 20–24 (19.9–20.9 s), on either axis.
    @Test(arguments: [TimelineAxis.edited, .source]) func aDragOverABackwardSeamKeepsThePartItBeganIn(_ axis: TimelineAxis) throws {
        var fixture = try project()
        let story = ClipRange(id: "story", startWordId: "t20", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t25", endWordId: "t29"), .init(id: "early", startWordId: "t20", endWordId: "t24")
        ])
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let model = editor(try app(), project: fixture)
        defer { model.close() }
        model.showsCuts = axis == .source
        for (anchor, head, expected) in [(4.0, 6.0, 28.9...29.9), (6.0, 4.0, 19.9...20.9)] {
            model.setTimelineRange(from: anchor, to: head, on: axis)
            let range = try #require(model.timelineRangeSource, "\(anchor)→\(head)")
            #expect(abs(range.lowerBound - expected.lowerBound) < 1e-6 && abs(range.upperBound - expected.upperBound) < 1e-6, "\(anchor)→\(head): \(range)")
        }
    }

    /// Words 10–14 (A), 15–19 (B) and 20–24 (C) played B–A–C: Play range over words 12–21 starts where B plays (Edited 0,
    /// take 14.9 s), not at word 12 in A, and stops where word 21 ends in C (Edited 11.9).
    @Test func playRangeOverWordsAcrossReorderedPartsStartsWhereTheFirstOfThemPlays() async throws {
        var fixture = try project()
        let story = ClipRange(id: "story", startWordId: "t10", endWordId: "t24", parts: [
            .init(id: "b", startWordId: "t15", endWordId: "t19"), .init(id: "a", startWordId: "t10", endWordId: "t14"),
            .init(id: "c", startWordId: "t20", endWordId: "t24")
        ])
        fixture.edits.cutWordIds = []
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let engine = ReportingPreview(), app = try app()
        let model = EditorModel(document: VoxClipDocument(project: fixture, demo: true), app: app, preview: engine)
        defer { model.close() }
        await model.start()
        engine.timeline = try #require(model.renderTimeline)
        #expect(abs(model.duration - 15) < 1e-6)
        try await waitForSeek("select t12", on: engine) { model.select("t12") }
        try await waitForSeek("extend to t21", on: engine) { model.select("t21", extend: true) }
        try await playTimelineRangeAndWait("reordered word selection", on: model, engine: engine)
        let stop = try #require(model.previewStop)
        #expect(abs(engine.editedTime) < 1e-6 && abs(stop - 11.9) < 1e-6, "\(engine.editedTime)–\(stop)")
        #expect(abs(model.sourceTime - 14.9) < 1e-6, "\(model.sourceTime)")
    }

    /// Show cuts on, the parts touching in the take and played in reverse, the words 0.0123457 s off the frame grid and
    /// the audio at 44.1 kHz: End, a frame step onto the end and Home land at the axis's ends, where the output ends and
    /// starts, though the take time at the end is (within a sample) where the first part starts.
    @Test(arguments: [44_100, 48_000]) func theSourceAxisEndsOfAReversedStoryOffTheGridAreTheOutputsEnds(_ rate: Int) async throws {
        var fixture = try project()
        fixture.media.source.audio?.sampleRate = rate
        for index in fixture.transcript?.words.indices ?? 0..<0 {
            fixture.transcript?.words[index].start += 0.0123457; fixture.transcript?.words[index].end += 0.0123457
        }
        let story = ClipRange(id: "story", startWordId: "t20", endWordId: "t29", parts: [
            .init(id: "late", startWordId: "t25", endWordId: "t29"), .init(id: "early", startWordId: "t20", endWordId: "t24")
        ])
        fixture.edits.clips = [story]; fixture.edits.activeClipId = story.id
        let model = editor(try app(), project: fixture)
        defer { model.close() }
        model.showsCuts = true
        let length = model.timelineLength(on: .source), sample = 1 / Double(rate)
        func at(_ shown: Double, _ edited: Double, _ note: String) {
            #expect(abs(model.timelinePlayhead(on: .source) - shown) < 2 * sample && abs(model.playhead - edited) < 2 * sample,
                    "\(note): Source \(model.timelinePlayhead(on: .source)), Edited \(model.playhead)")
        }
        model.seekTimeline(3, on: .source); await settle()
        model.seekTimelineBoundary(end: true); await settle()
        at(length, model.duration, "End")
        model.seekTimeline(((length * 30 - 1e-6).rounded(.up) - 1) / 30, on: .source, exact: true); await settle()
        model.stepTimelineFrame(1); await settle()
        at(length, model.duration, "A frame step onto the end")
        model.seekTimelineBoundary(end: false); await settle()
        at(0, 0, "Home")
    }

    @Test(arguments: [CGFloat(700), 1280]) func everyRangeActionShowsInTheEditBar(_ width: CGFloat) throws {
        let app = try app(), model = editor(app, project: try project()), shell = WorkspaceShell(app: app)
        defer { model.close() }
        _ = model.setTimelineRange(from: 12.4, to: 17.06, on: .source)
        let size = NSSize(width: width, height: 210)
        let host = ShellHost.controller(TimelinePanel(model: model, shell: shell), app: app)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = host
        defer { window.close() }
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutSubtreeIfNeeded()
        let rects = DebugRightColumn.markers(in: host.view)
        for marker in ["timeline.cutSelection", "timeline.playRange", "timeline.askClaude", "timeline.addTitle", "timeline.trimToRange", "timeline.makeClip"] {
            let rect = try #require(rects[marker], "\(marker) at \(width) pt")
            #expect(rect.width > 5 && rect.minX >= 0 && rect.maxX <= width, "\(marker): \(rect)")
        }
    }

    // MARK: Word ticks

    @Test func a1TicksWordEdgesFromAHundredPointsPerSecond() throws {
        let app = try app(), model = editor(app, project: try project())
        defer { model.close() }
        model.showsCuts = true
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        canvas.renderContent()
        canvas.auditViewport(.init(axis: .source, ptPerSecond: 99, origin: 12.5, width: canvas.viewport.width))
        canvas.audio.layer?.displayIfNeeded()
        #expect(canvas.audio.state.wordStarts.isEmpty && canvas.audio.drawn.wordTicks == 0)
        canvas.auditViewport(.init(axis: .source, ptPerSecond: 120, origin: 12.5, width: canvas.viewport.width))
        canvas.audio.layer?.displayIfNeeded()
        let starts = canvas.audio.state.wordStarts, ends = canvas.audio.state.wordEnds
        #expect(starts.first == 13 && starts.contains(14) && ends.first.map { abs($0 - 12.8) < 1e-9 } == true, "Source ticks cut words too")
        #expect(canvas.audio.drawn.wordTicks == starts.count + ends.count && starts.count >= 7)
        let bitmap = try DebugTimeline.sRGBBitmap(of: canvas.audio)
        let scale = CGFloat(bitmap.pixelsWide) / canvas.audio.bounds.width
        let tick = try DebugTimeline.swatch("timeline.tick", over: "timeline.audioPiece")
        func shows(_ time: Double, _ y: CGFloat) -> Bool {
            let pixel = DebugTimeline.pixel(bitmap, x: Int((canvas.headerWidth + canvas.viewport.x(time) + 0.5) * scale), y: Int(y * scale))
            return pixel.count == 3 && zip(pixel, tick).allSatisfy { abs($0 - $1) < 3.0 / 255 }
        }
        #expect(shows(13, TimelineAudioLane.pieceInset + 2), "A start hangs from the top")
        #expect(!shows(13, canvas.audio.bounds.height - TimelineAudioLane.pieceInset - 2))
        model.showsCuts = false; canvas.renderContent()
        canvas.auditViewport(.init(axis: .edited, ptPerSecond: 120, origin: 2, width: canvas.viewport.width))
        let edited = canvas.audio.state.wordStarts
        let folded = model.timelineTime(source: 14, on: .edited), next = model.timelineTime(source: 16, on: .edited)
        #expect(edited.contains(next) && !edited.contains { abs($0 - folded) < 1e-9 }, "Edited ticks only the words that play")
    }

    // MARK: Helpers

    private func settle() async { for _ in 0..<100 { await Task.yield() } }

    private func waitUntil(_ label: String, timeout: Duration = .seconds(5), condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "\(label)")
    }

    private func drainEvents(_ label: String, on engine: ReportingPreview, timeout: Duration = .seconds(5)) async throws {
        try #require(await engine.waitForEvents(timeout: timeout), "\(label): preview events did not drain")
    }

    private func waitForSeek(_ label: String, on engine: ReportingPreview, timeout: Duration = .seconds(5),
                             after action: () -> Void) async throws {
        let target = engine.completedSeeks + 1
        action()
        try #require(await engine.waitForSeek(target, timeout: timeout), "\(label): seek did not complete")
        try await drainEvents(label, on: engine, timeout: timeout)
    }

    private func playTimelineRangeAndWait(_ label: String, on model: EditorModel, engine: ReportingPreview,
                                          timeout: Duration = .seconds(5)) async throws {
        try await waitForSeek(label, on: engine, timeout: timeout) { model.playTimelineRange() }
        try await waitUntil("\(label): playback did not start", timeout: timeout) {
            model.previewStop != nil && engine.isPlaying && model.isPlaying
        }
        try await drainEvents(label, on: engine, timeout: timeout)
    }

    private func app() throws -> AppModel {
        let parent = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("voxclip-precision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Cache"), withIntermediateDirectories: true)
        return AppModel(settingsStore: PrecisionTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
    }

    /// A 60-second, 30 fps take of 0.8-second words a second apart, with Clip 1 on words 10–29
    /// and words 14 and 15 cut.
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

    /// An editor with All tracks on: these checks place lanes at their full heights (issue #136 tests the defaults).
    private func editor(_ app: AppModel, project: Project) -> EditorModel {
        let model = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        model.timelineAllTracks = true
        return model
    }

    /// The lanes as the panel sizes them, in a dark window that is never shown.
    private func windowed(_ model: EditorModel) -> (canvas: TimelineCanvasView, window: NSWindow) {
        let canvas = TimelineCanvasView(model: model)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1056, height: TimelineMetrics.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = canvas
        return (canvas, window)
    }

    private func key(_ code: UInt16, _ characters: String = "", shift: Bool = false, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? flags.union(.shift) : flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: code))
    }

    /// A left-button event at `point` in the canvas (top-left origin).
    private func mouse(_ type: NSEvent.EventType, _ point: NSPoint, in canvas: NSView, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: flags, timestamp: 0,
                                        windowNumber: canvas.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }
}
#endif
