#if DEBUG
import AppKit
import AVFoundation
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// A deterministic, manually gated preview engine for scrubbing tests: every seek suspends
/// until released, recording concurrency (`maxInFlight`), exactness, and optionally emitting
/// a stale `.time` event right before returning.
@MainActor private final class GatedScrubPreview: PreviewEngine {
    struct SeekCall: Equatable {
        let edited: Double
        let exact: Bool
    }

    let events: AsyncStream<PreviewEvent>
    private let continuation: AsyncStream<PreviewEvent>.Continuation
    private(set) var isPlaying = false
    private(set) var editedTime = 0.0
    var installedTimeline: RenderTimeline?

    private(set) var calls: [SeekCall] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    var emitTimeOnComplete = true

    private var gates: [CheckedContinuation<Void, Never>] = []

    init() {
        let stream = AsyncStream<PreviewEvent>.makeStream(bufferingPolicy: .unbounded)
        events = stream.stream
        continuation = stream.continuation
    }

    func load(_ request: RenderRequest) async throws {
        installedTimeline = request.timeline
    }

    func update(_ request: RenderRequest) async throws {
        installedTimeline = request.timeline
    }

    func seek(to editedTime: Double, exact: Bool) async throws {
        calls.append(SeekCall(edited: editedTime, exact: exact))
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        await withCheckedContinuation { continuation in
            gates.append(continuation)
        }
        self.editedTime = editedTime
        if emitTimeOnComplete {
            let source = installedTimeline?.sourceTime(editedTime) ?? editedTime
            continuation.yield(.time(edited: editedTime, source: source))
        }
    }

    func emitStaleTime(edited: Double) {
        let source = installedTimeline?.sourceTime(edited) ?? edited
        continuation.yield(.time(edited: edited, source: source))
    }

    func waitForStartCount(_ target: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        await TestDeadline.until(timeout: .seconds(30), sourceLocation: sourceLocation) { self.calls.count >= target }
    }

    func releaseOldest() {
        guard !gates.isEmpty else { return }
        gates.removeFirst().resume()
    }

    func releaseAll() {
        let pending = gates
        gates.removeAll()
        for gate in pending { gate.resume() }
    }

    func play() { isPlaying = true; continuation.yield(.playing(true)) }
    func pause() { isPlaying = false; continuation.yield(.playing(false)) }
    func close() {
        releaseAll()
        continuation.finish()
    }
}

@Suite("Timeline scrubbing", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil, "Use an isolated VOXCLIP_DATA_DIR"), .offlineFixtures)
@MainActor struct TimelineScrubbingTests {
    private func makeApp() throws -> AppModel {
        let parent = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("voxclip-scrub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Cache"), withIntermediateDirectories: true)
        return AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
    }

    private func makeProject() throws -> Project {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        project.media.source.durationSeconds = 60
        project.transcript?.durationSeconds = 60
        project.transcript?.words = (0..<60).map { index in
            let start = Double(index)
            return TimedWord(id: "s\(index)", text: index % 10 == 9 ? "word." : "word", start: start, end: start + 0.8)
        }
        project.edits = ProjectEdits(cutWordIds: ["s14", "s15"])
        return project
    }

    private func windowed(_ model: EditorModel) -> (canvas: TimelineCanvasView, window: NSWindow) {
        _ = NSApplication.shared
        let canvas = TimelineCanvasView(model: model)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1056, height: TimelineMetrics.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()
        canvas.renderContent()
        return (canvas, window)
    }

    private func mouse(_ type: NSEvent.EventType, _ point: NSPoint, in canvas: NSView) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
                                        timestamp: 0, windowNumber: canvas.window?.windowNumber ?? 0,
                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func settle() async {
        for _ in 0..<25 { await Task.yield() }
    }

    @Test(.timeLimit(.minutes(1))) func rulerScrubMovesNeedleEveryDragCoalescesToOneInFlightSeekAndLandsExactOnMouseUp() async throws {
        let app = try makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let engine = GatedScrubPreview()
        let model = EditorModel(document: VoxClipDocument(project: try makeProject(), demo: true), app: app, preview: engine)
        defer { engine.releaseAll(); model.close() }
        await model.start()
        engine.installedTimeline = model.renderTimeline
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }

        let y = canvas.rulerRow.y + 12
        func rulerPoint(edited: Double) -> NSPoint {
            NSPoint(x: canvas.headerWidth + canvas.viewport.x(edited), y: y)
        }

        let startTarget = 4.0
        canvas.mouseDown(with: try mouse(.leftMouseDown, rulerPoint(edited: startTarget), in: canvas))
        #expect(abs(model.playhead - startTarget) < 0.05, "Needle moves immediately on ruler mouseDown")
        #expect(abs(model.viewerPlaybackPosition.time - startTarget) < 0.05)
        #expect(abs(Double(canvas.overlay.playhead.transform.m41) - canvas.viewport.x(startTarget)) < 1.0)

        await engine.waitForStartCount(1)
        #expect(engine.calls.count == 1)
        #expect(engine.calls[0].exact == false, "Drag seeks must use coarse tolerance")
        #expect(engine.maxInFlight == 1)

        // Send 10 drag events while seek #1 is still blocked in flight.
        let dragTargets = (1...10).map { 6.0 + Double($0) * 2.5 } // 8.5 .. 31.0
        for target in dragTargets {
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, rulerPoint(edited: target), in: canvas))
            #expect(abs(model.playhead - target) < 0.05, "Playhead must follow every drag event (\(target))")
            #expect(abs(model.viewerPlaybackPosition.time - target) < 0.05, "Time readout must follow every drag event (\(target))")
            #expect(abs(Double(canvas.overlay.playhead.transform.m41) - canvas.viewport.x(target)) < 1.0, "Needle layer must follow every drag event (\(target))")
        }
        await settle()
        #expect(engine.calls.count == 1, "No second seek starts while seek #1 is still in flight")
        #expect(engine.maxInFlight == 1)

        // A stale time event from playback/AVPlayer arriving while seeking must never pull the needle back.
        let latestDrag = try #require(dragTargets.last)
        engine.emitStaleTime(edited: startTarget)
        await settle()
        #expect(abs(model.playhead - latestDrag) < 0.05, "Stale .time during seek must not pull needle back")

        // Seek #1 finishes late and emits its old time: needle stays at latestDrag, and seek #2 starts for latestDrag.
        engine.releaseOldest()
        await engine.waitForStartCount(2)
        await settle()
        #expect(abs(model.playhead - latestDrag) < 0.05, "Late seek #1 completion must never pull needle back")
        #expect(engine.calls.count == 2, "Intermediate drag positions coalesce into the latest target")
        #expect(engine.maxInFlight == 1)
        #expect(abs(engine.calls[1].edited - latestDrag) < 0.05)
        #expect(engine.calls[1].exact == false)

        // Release mouse at a final position while seek #2 is still in flight: mouse-up lands on the exact frame with the
        // ordinary seek, which doesn't wait for the coarse one. Only it may overtake a coarse seek.
        let releaseTarget = 33.25
        canvas.mouseUp(with: try mouse(.leftMouseUp, rulerPoint(edited: releaseTarget), in: canvas))
        #expect(abs(model.playhead - releaseTarget) < 0.05)
        await engine.waitForStartCount(3)
        #expect(engine.maxInFlight == 2, "Mouse-up's exact seek overtakes the coarse seek in flight")
        #expect(abs(engine.calls[2].edited - releaseTarget) < 0.05)
        #expect(engine.calls[2].exact == true, "Mouse-up must issue an exact seek")

        // Seek #2 finishes late with its stale time (latestDrag): needle stays at releaseTarget, and no further seek starts.
        engine.releaseOldest()
        await settle()
        #expect(abs(model.playhead - releaseTarget) < 0.05, "Late seek #2 completion must not pull needle back from mouseUp")
        #expect(engine.calls.count == 3)

        // Complete the final exact seek.
        engine.releaseOldest()
        await settle()
        #expect(engine.inFlight == 0)
        #expect(engine.calls.count == 3)
        #expect(abs(model.playhead - releaseTarget) < 0.05)
        #expect(abs(engine.editedTime - releaseTarget) < 0.05)

        // Once the landing seek has landed, the player's clock moves the needle again.
        engine.emitStaleTime(edited: 40)
        await settle()
        #expect(abs(model.playhead - 40) < 0.05, "Playback ticks move the needle after the scrub has landed")
    }

    @Test(.timeLimit(.minutes(1))) func aSeekThatNeverReturnsHoldsTheClockOnlyUntilSomethingElseTakesOver() async throws {
        let app = try makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let engine = GatedScrubPreview()
        engine.emitTimeOnComplete = false
        let model = EditorModel(document: VoxClipDocument(project: try makeProject(), demo: true), app: app, preview: engine)
        defer { engine.releaseAll(); model.close() }
        await model.start()
        engine.installedTimeline = model.renderTimeline
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        let y = canvas.rulerRow.y + 12
        func rulerPoint(edited: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(edited), y: y) }

        // Neither the coarse drag seek nor the exact landing seek ever returns.
        canvas.mouseDown(with: try mouse(.leftMouseDown, rulerPoint(edited: 10), in: canvas))
        await engine.waitForStartCount(1)
        canvas.mouseUp(with: try mouse(.leftMouseUp, rulerPoint(edited: 12), in: canvas))
        await engine.waitForStartCount(2)
        engine.emitStaleTime(edited: 5)
        await settle()
        #expect(abs(model.playhead - 12) < 0.05, "The scrub holds the needle while its landing seek is current")

        // Space (play) takes over from the stuck seek: playback ticks move the needle again.
        model.transport(" ")
        engine.emitStaleTime(edited: 20)
        await settle()
        #expect(abs(model.playhead - 20) < 0.05, "A newer seek intent hands the needle back to the player's clock")

        // A drag cut short (the canvas goes away mid-drag) hands the needle back too.
        canvas.mouseDown(with: try mouse(.leftMouseDown, rulerPoint(edited: 30), in: canvas))
        #expect(abs(model.playhead - 30) < 0.05)
        canvas.tearDown()
        engine.emitStaleTime(edited: 25)
        await settle()
        #expect(abs(model.playhead - 25) < 0.05, "A cancelled scrub hands the needle back to the player's clock")
    }

    @Test(.timeLimit(.minutes(1))) func overviewScrubMovesNeedleEveryDragCoalescesAndLandsExactOnMouseUp() async throws {
        let app = try makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let engine = GatedScrubPreview()
        let model = EditorModel(document: VoxClipDocument(project: try makeProject(), demo: true), app: app, preview: engine)
        defer { engine.releaseAll(); model.close() }
        await model.start()
        engine.installedTimeline = model.renderTimeline
        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }

        let y = canvas.overview.frame.midY
        func overviewPoint(source: Double) -> NSPoint {
            NSPoint(x: canvas.overview.x(source), y: y)
        }

        let startSource = 5.0
        canvas.mouseDown(with: try mouse(.leftMouseDown, overviewPoint(source: startSource), in: canvas))
        #expect(abs(model.sourceTime - startSource) < 0.25)
        await engine.waitForStartCount(1)
        #expect(engine.calls[0].exact == false)

        let dragSources = (1...8).map { 8.0 + Double($0) * 4.0 } // 12 .. 40
        for source in dragSources {
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, overviewPoint(source: source), in: canvas))
            #expect(abs(model.sourceTime - source) < 0.25, "Overview drag must move sourceTime on every event (\(source))")
            #expect(abs(Double(canvas.overlay.overviewPlayhead.transform.m41) - Double(canvas.overview.x(source))) < 2.0)
        }
        await settle()
        #expect(engine.calls.count == 1)
        #expect(engine.maxInFlight == 1)

        // Release at final source time while seek #1 is still in flight.
        let finalSource = 44.0
        canvas.mouseUp(with: try mouse(.leftMouseUp, overviewPoint(source: finalSource), in: canvas))
        #expect(abs(model.sourceTime - finalSource) < 0.25)

        // The exact mouse-up seek starts at once, overtaking seek #1; seek #1 completes late and is ignored.
        await engine.waitForStartCount(2)
        #expect(engine.maxInFlight == 2, "Mouse-up's exact seek overtakes the coarse seek in flight")
        engine.releaseOldest()
        await settle()
        #expect(abs(model.sourceTime - finalSource) < 0.25, "Late overview seek must not pull needle back")
        #expect(engine.calls.count == 2)
        #expect(engine.calls[1].exact == true, "Overview mouse-up must land with an exact seek")
        let expectedEdited = try #require(model.renderTimeline).mapTime(finalSource)
        #expect(abs(engine.calls[1].edited - expectedEdited) < 0.25)

        engine.releaseOldest()
        await settle()
        #expect(engine.inFlight == 0)
        #expect(abs(model.sourceTime - finalSource) < 0.25)
    }

    @Test(.timeLimit(.minutes(1))) func nativePreviewUsesCoarseToleranceDuringDragAndZeroToleranceOnMouseUp() async throws {
        let app = try makeApp()
        defer { try? FileManager.default.removeItem(at: app.locations.root) }
        let shared = try SharedResources.locate()
        let mediaURL = shared.root.appendingPathComponent("fixtures/media/bars-1080p.mp4")
        var project = try makeProject()
        project.media.source.absolutePath = mediaURL.path
        project.media.source.durationSeconds = 5
        project.transcript?.durationSeconds = 5
        project.transcript?.words = (0..<5).map { index in
            TimedWord(id: "m\(index)", text: "word\(index)", start: Double(index), end: Double(index) + 0.8)
        }
        project.edits = ProjectEdits()

        let controller = PreviewPlayerController()
        let model = EditorModel(document: VoxClipDocument(project: project, demo: false), app: app, preview: controller)
        defer { model.close() }
        model.mediaResolved = true
        model.refresh()
        await model.updatePreview(load: true)

        var recordedTolerances: [CMTime] = []
        var gates: [CheckedContinuation<Void, Never>] = []
        controller.seekPlayerForTest = { _, _, tolerance in
            recordedTolerances.append(tolerance)
            await withCheckedContinuation { gates.append($0) }
            return true
        }
        defer { let pending = gates; gates.removeAll(); pending.forEach { $0.resume() } }
        func waitForSeeks(_ n: Int) async {
            await TestDeadline.until(timeout: .seconds(30)) { recordedTolerances.count >= n }
        }

        let (canvas, window) = windowed(model)
        defer { canvas.tearDown(); window.close() }
        let y = canvas.rulerRow.y + 12
        func p(_ t: Double) -> NSPoint { NSPoint(x: canvas.headerWidth + canvas.viewport.x(t), y: y) }

        canvas.mouseDown(with: try mouse(.leftMouseDown, p(1.0), in: canvas))
        await waitForSeeks(1)
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(2.0), in: canvas))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, p(3.0), in: canvas))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p(3.5), in: canvas))
        #expect(recordedTolerances.count == 1)
        #expect(recordedTolerances[0] == CMTime(seconds: 0.1, preferredTimescale: 600), "Scrubbing uses ±0.1 s tolerance")

        gates.removeFirst().resume()
        await waitForSeeks(2)
        #expect(recordedTolerances.count == 2)
        #expect(recordedTolerances[1] == .zero, "Mouse-up uses zero tolerance for exact landing")
        gates.removeFirst().resume()
        await settle()
    }
}
#endif
