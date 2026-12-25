#if DEBUG
import AppKit
import AVFoundation
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// A deterministic preview engine for scrubbing tests: every seek waits until the test releases it by its index. As the
/// real player does, a seek that a newer one superseded lands nowhere and reports no time. Every event it puts on the
/// stream is counted, so a test can wait for the editor to have handled them all instead of yielding a fixed number of
/// times.
@MainActor private final class GatedScrubPreview: PreviewEngine {
    struct SeekCall: Equatable {
        let edited: Double
        let exact: Bool
        /// The same request, give or take a pointer-to-time rounding.
        func `is`(_ edited: Double, exact: Bool) -> Bool { abs(self.edited - edited) < 0.05 && self.exact == exact }
    }

    let events: AsyncStream<PreviewEvent>
    private let continuation: AsyncStream<PreviewEvent>.Continuation
    private(set) var isPlaying = false
    private(set) var editedTime = 0.0
    var installedTimeline: RenderTimeline?

    private(set) var calls: [SeekCall] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var completed = 0
    private(set) var yielded = 0
    private var seekRevision = 0
    private var gates: [Int: CheckedContinuation<Void, Never>] = [:]

    init() {
        let stream = AsyncStream<PreviewEvent>.makeStream(bufferingPolicy: .unbounded)
        events = stream.stream
        continuation = stream.continuation
    }

    private func yield(_ event: PreviewEvent) {
        yielded += 1
        continuation.yield(event)
    }

    func load(_ request: RenderRequest) async throws { installedTimeline = request.timeline }
    func update(_ request: RenderRequest) async throws { installedTimeline = request.timeline }

    func seek(to editedTime: Double, exact: Bool) async throws {
        let index = calls.count
        calls.append(SeekCall(edited: editedTime, exact: exact))
        seekRevision += 1
        let revision = seekRevision
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1; completed += 1 }
        await withCheckedContinuation { gates[index] = $0 }
        guard revision == seekRevision else { throw CancellationError() }
        self.editedTime = editedTime
        yield(.time(edited: editedTime, source: installedTimeline?.sourceTime(editedTime) ?? editedTime))
    }

    /// A tick from the player's clock.
    func tick(edited: Double) {
        yield(.time(edited: edited, source: installedTimeline?.sourceTime(edited) ?? edited))
    }

    func release(_ index: Int) { gates.removeValue(forKey: index)?.resume() }

    func releaseAll() {
        let pending = gates.values
        gates.removeAll()
        for gate in pending { gate.resume() }
    }

    func waitForStartCount(_ target: Int, timeout: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await TestDeadline.until(timeout: timeout, sourceLocation: sourceLocation) { self.calls.count >= target }
    }

    func waitForCompletions(_ target: Int, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await TestDeadline.until(timeout: .seconds(10), sourceLocation: sourceLocation) { self.completed >= target }
    }

    func play() { isPlaying = true; yield(.playing(true)) }
    func pause() { isPlaying = false; yield(.playing(false)) }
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

    /// 60 one-second words with s14 and s15 cut; `clips` are added without opening one.
    private func makeProject(clips: [ClipRange] = []) throws -> Project {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        project.media.source.durationSeconds = 60
        project.transcript?.durationSeconds = 60
        project.transcript?.words = (0..<60).map { index in
            let start = Double(index)
            return TimedWord(id: "s\(index)", text: index % 10 == 9 ? "word." : "word", start: start, end: start + 0.8)
        }
        project.edits = ProjectEdits(cutWordIds: ["s14", "s15"], clips: clips)
        return project
    }

    @MainActor private struct Rig {
        let app: AppModel
        let engine: GatedScrubPreview
        let model: EditorModel
        let canvas: TimelineCanvasView
        let window: NSWindow

        func rulerPoint(_ time: Double) -> NSPoint {
            NSPoint(x: canvas.headerWidth + canvas.viewport.x(time), y: canvas.rulerRow.y + 12)
        }
        func overviewPoint(source: Double) -> NSPoint { NSPoint(x: canvas.overview.x(source), y: canvas.overview.frame.midY) }

        func mouse(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
                                            timestamp: 0, windowNumber: canvas.window?.windowNumber ?? 0,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func down(_ point: NSPoint) throws { canvas.mouseDown(with: try mouse(.leftMouseDown, point)) }
        func drag(_ point: NSPoint) throws { canvas.mouseDragged(with: try mouse(.leftMouseDragged, point)) }
        func up(_ point: NSPoint) throws { canvas.mouseUp(with: try mouse(.leftMouseUp, point)) }

        /// Waits until the editor has handled every event the engine sent.
        func handled(sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
            await TestDeadline.until(timeout: .seconds(10), sourceLocation: sourceLocation) { model.previewEventsHandledForAudit >= engine.yielded }
        }

        func tearDown() {
            canvas.tearDown(); window.close()
            engine.releaseAll(); model.close()
            try? FileManager.default.removeItem(at: app.locations.root)
        }
    }

    private func rig(clips: [ClipRange] = []) async throws -> Rig {
        let app = try makeApp()
        let engine = GatedScrubPreview()
        let model = EditorModel(document: VoxClipDocument(project: try makeProject(clips: clips), demo: true), app: app, preview: engine)
        await model.start()
        engine.installedTimeline = model.renderTimeline
        _ = NSApplication.shared
        let canvas = TimelineCanvasView(model: model)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1056, height: TimelineMetrics.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()
        canvas.renderContent()
        return Rig(app: app, engine: engine, model: model, canvas: canvas, window: window)
    }

    /// The press at 4 s whose coarse seek never returns on its own, and the hand dragged on to 31 s.
    private func stuckAt31(_ rig: Rig) async throws {
        try rig.down(rig.rulerPoint(4))
        try #require(await rig.engine.waitForStartCount(1))
        try #require(rig.engine.calls[0].is(4, exact: false))
        try rig.drag(rig.rulerPoint(31))
        try #require(abs(rig.model.playhead - 31) < 0.05)
        try #require(rig.engine.calls.count == 1)
    }

    /// After an ending that continues from the hand: the player is asked exactly for 31 s, the stuck 4 s seek finishing
    /// late changes nothing, and no coarse seek follows.
    private func continuesExactlyFrom31(_ rig: Rig, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let engine = rig.engine
        try #require(await engine.waitForStartCount(2), sourceLocation: sourceLocation)
        #expect(engine.calls[1].is(31, exact: true), sourceLocation: sourceLocation)
        engine.release(0)
        try #require(await engine.waitForCompletions(1), sourceLocation: sourceLocation)
        #expect(await rig.handled(sourceLocation: sourceLocation))
        #expect(abs(rig.model.playhead - 31) < 0.05, "the late 4 s seek reports nothing", sourceLocation: sourceLocation)
        engine.release(1)
        try #require(await engine.waitForCompletions(2), sourceLocation: sourceLocation)
        #expect(await rig.handled(sourceLocation: sourceLocation))
        #expect(abs(engine.editedTime - 31) < 0.05 && abs(rig.model.playhead - 31) < 0.05, sourceLocation: sourceLocation)
        #expect(engine.calls.count == 2, "no coarse seek follows the ending", sourceLocation: sourceLocation)
    }

    @Test(.timeLimit(.minutes(1))) func rulerScrubMovesNeedleEveryDragCoalescesToOneInFlightSeekAndLandsExactOnMouseUp() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        let engine = rig.engine, model = rig.model, canvas = rig.canvas

        let startTarget = 4.0
        try rig.down(rig.rulerPoint(startTarget))
        #expect(abs(model.playhead - startTarget) < 0.05, "Needle moves immediately on ruler mouseDown")
        #expect(abs(model.viewerPlaybackPosition.time - startTarget) < 0.05)
        #expect(abs(Double(canvas.overlay.playhead.transform.m41) - canvas.viewport.x(startTarget)) < 1.0)

        try #require(await engine.waitForStartCount(1))
        #expect(engine.calls[0].exact == false, "Drag seeks must use coarse tolerance")

        // Send 10 drag events while seek #0 is still blocked in flight.
        let dragTargets = (1...10).map { 6.0 + Double($0) * 2.5 } // 8.5 .. 31.0
        for target in dragTargets {
            try rig.drag(rig.rulerPoint(target))
            #expect(abs(model.playhead - target) < 0.05, "Playhead must follow every drag event (\(target))")
            #expect(abs(model.viewerPlaybackPosition.time - target) < 0.05, "Time readout must follow every drag event (\(target))")
            #expect(abs(Double(canvas.overlay.playhead.transform.m41) - canvas.viewport.x(target)) < 1.0, "Needle layer must follow every drag event (\(target))")
        }
        #expect(engine.calls.count == 1, "No second seek starts while seek #0 is still in flight")

        // A tick from the player's clock while the hand is down never pulls the needle back.
        let latestDrag = try #require(dragTargets.last)
        engine.tick(edited: startTarget)
        #expect(await rig.handled())
        #expect(abs(model.playhead - latestDrag) < 0.05, "A tick during the drag must not pull the needle back")

        // Seek #0 finishes and reports its 4 s: the needle stays, and seek #1 starts for the latest target.
        engine.release(0)
        try #require(await engine.waitForStartCount(2))
        #expect(await rig.handled())
        #expect(abs(model.playhead - latestDrag) < 0.05, "Late seek #0 completion must never pull the needle back")
        #expect(engine.calls.count == 2, "Intermediate drag positions coalesce into the latest target")
        #expect(engine.maxInFlight == 1)
        #expect(engine.calls[1].is(latestDrag, exact: false))

        // Release while seek #1 is in flight: mouse-up lands on the exact frame with the ordinary seek, which doesn't wait
        // for the coarse one. Only it may overtake a coarse seek.
        let releaseTarget = 33.25
        try rig.up(rig.rulerPoint(releaseTarget))
        #expect(abs(model.playhead - releaseTarget) < 0.05)
        try #require(await engine.waitForStartCount(3))
        #expect(engine.maxInFlight == 2, "Mouse-up's exact seek overtakes the coarse seek in flight")
        #expect(engine.calls[2].is(releaseTarget, exact: true), "Mouse-up must issue an exact seek")

        // While the landing seek runs, a tick does not move the needle; the superseded seek #1 reports nothing.
        engine.tick(edited: latestDrag)
        engine.release(1)
        try #require(await engine.waitForCompletions(2))
        #expect(await rig.handled())
        #expect(abs(model.playhead - releaseTarget) < 0.05, "Nothing late pulls the needle back from the release")

        engine.release(2)
        try #require(await engine.waitForCompletions(3))
        #expect(await rig.handled())
        #expect(engine.calls.count == 3)
        #expect(abs(model.playhead - releaseTarget) < 0.05)
        #expect(abs(engine.editedTime - releaseTarget) < 0.05)

        // Once the landing seek has landed, the player's clock moves the needle again.
        engine.tick(edited: 40)
        #expect(await rig.handled())
        #expect(abs(model.playhead - 40) < 0.05, "Playback ticks move the needle after the scrub has landed")
    }

    @Test(.timeLimit(.minutes(1))) func spaceDuringAStuckDragPlaysFromTheHand() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        try await stuckAt31(rig)
        rig.model.transport(" ")
        #expect(rig.engine.isPlaying)
        try await continuesExactlyFrom31(rig)
        // Playback took over: its ticks move the needle.
        rig.engine.tick(edited: 32)
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - 32) < 0.05)
    }

    @Test(.timeLimit(.minutes(1))) func lDuringAStuckDragPlaysFromTheHand() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        try await stuckAt31(rig)
        rig.model.transport("l")
        #expect(rig.engine.isPlaying)
        try await continuesExactlyFrom31(rig)
    }

    @Test(.timeLimit(.minutes(1))) func escapeOnTheRulerLandsExactlyWhereTheHandIs() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        try await stuckAt31(rig)
        #expect(rig.canvas.interaction.key(53, shift: false))
        try rig.up(rig.rulerPoint(40))
        try await continuesExactlyFrom31(rig)
    }

    /// J goes back from the hand's place; what ends the drag after it (L, Escape) must not return to the hand.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func jDuringADragIsNotUndoneByTheHand(thenEscape: Bool) async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        let engine = rig.engine
        try await stuckAt31(rig)
        rig.model.transport("j")
        try #require(await engine.waitForStartCount(2))
        #expect(engine.calls[1].exact)
        let back = engine.calls[1].edited
        #expect(back < 30 && back > 25, "three seconds back from the hand")

        // The stuck 4 s seek returns: its worker must not go on to 31 s over J's seek.
        engine.release(0)
        engine.release(1)
        try #require(await engine.waitForCompletions(2))
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - back) < 0.05)

        if thenEscape {
            #expect(rig.canvas.interaction.key(53, shift: false))
            try rig.up(rig.rulerPoint(31))
        } else {
            rig.model.transport("l")
            #expect(engine.isPlaying)
        }
        engine.tick(edited: back + 0.5)
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - back - 0.5) < 0.05, "the clock goes on from J's place")
        #expect(engine.calls.count == 2, "nothing seeks back to the hand")
    }

    /// Show Cuts and a zoom change the timeline under the hand without a rebuild: the drag ends where the hand was.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aViewChangeDuringAStuckDragLandsWhereTheHandWas(showsCuts: Bool) async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        try await stuckAt31(rig)
        if showsCuts { rig.model.toggleShowsCuts(); rig.canvas.renderContent() } else { rig.canvas.zoom(by: 2) }
        try rig.up(rig.rulerPoint(20))
        try await continuesExactlyFrom31(rig)
    }

    /// While the recording is being bound again the preview takes no seeks: a drag moves nothing, and the needle follows
    /// the replacement's clock.
    @Test(.timeLimit(.minutes(1))) func aDragWhileTheRecordingIsBoundAgainMovesNothing() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        let engine = rig.engine, before = rig.model.playhead
        rig.model.rebindRecordingPreview()
        try #require(rig.model.playbackRecordingHold != nil)
        try rig.down(rig.rulerPoint(4))
        try rig.drag(rig.rulerPoint(31))
        try rig.up(rig.rulerPoint(31))
        #expect(rig.model.playhead == before)
        engine.tick(edited: 12)
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - 12) < 0.05, "the needle follows the clock")
        #expect(engine.calls.isEmpty, "no seek reaches the preview being replaced")
    }

    @Test(.timeLimit(.minutes(1))) func undoDuringAStuckDragHandsTheHandToTheRebuild() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        rig.model.undoManager = undo
        undo.beginUndoGrouping(); rig.model.apply(.cutSelection(ids: ["s50"]), name: "Cut selection"); undo.endUndoGrouping()
        rig.canvas.renderContent()
        try await stuckAt31(rig)
        undo.undo()
        // The pointer's next event belongs to a gesture the Undo ended: it seeks nothing.
        try rig.drag(rig.rulerPoint(45))
        try await continuesExactlyFrom31(rig)
    }

    @Test(.timeLimit(.minutes(1))) func aClipSwitchDuringAStuckDragHandsTheHandToTheRebuild() async throws {
        let rig = try await rig(clips: [ClipRange(id: "both", startWordId: "s2", endWordId: "s45", origin: .ai)])
        defer { rig.tearDown() }
        try await stuckAt31(rig)
        #expect(rig.model.setScope("both"))
        try rig.drag(rig.rulerPoint(20))
        try await continuesExactlyFrom31(rig)
    }

    @Test(.timeLimit(.minutes(1))) func aSecondDragStartsWhileTheFirstWorkersSeekNeverReturns() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        let engine = rig.engine
        try rig.down(rig.rulerPoint(4))
        try #require(await engine.waitForStartCount(1))
        try rig.up(rig.rulerPoint(10))
        try #require(await engine.waitForStartCount(2))
        engine.release(1)
        try #require(await engine.waitForCompletions(1))

        // Seek #0 still has not returned. A new press seeks at once.
        try rig.down(rig.rulerPoint(20))
        try #require(await engine.waitForStartCount(3))
        #expect(engine.calls[2].is(20, exact: false))
        try rig.up(rig.rulerPoint(20))
        try #require(await engine.waitForStartCount(4))
        #expect(engine.calls[3].is(20, exact: true))
    }

    @Test(.timeLimit(.minutes(1))) func aStalledLandingHoldsTheClockOnlyUntilPlaybackTakesOver() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        let engine = rig.engine
        try rig.down(rig.rulerPoint(10))
        try #require(await engine.waitForStartCount(1))
        try rig.up(rig.rulerPoint(12))
        try #require(await engine.waitForStartCount(2))
        engine.tick(edited: 5)
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - 12) < 0.05, "The scrub holds the needle while its landing seek runs")

        // L starts playback while the landing seek is stuck: playback takes over, and its ticks move the needle.
        rig.model.transport("l")
        engine.tick(edited: 20)
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - 20) < 0.05, "Playback hands the needle back to the player's clock")

        // A drag cut short (the canvas goes away mid-drag) hands the needle back too.
        try rig.down(rig.rulerPoint(30))
        #expect(abs(rig.model.playhead - 30) < 0.05)
        rig.canvas.tearDown()
        engine.tick(edited: 25)
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - 25) < 0.05, "A cancelled scrub hands the needle back to the player's clock")
    }

    @Test(.timeLimit(.minutes(1))) func aRebuildWithAnotherOffsetInstallsUnderARestingHand() async throws {
        let rig = try await rig(clips: [ClipRange(id: "late", startWordId: "s40", endWordId: "s49", origin: .ai)])
        defer { rig.tearDown() }
        let fullTake = try #require(rig.model.renderTimeline)
        #expect(rig.model.setScope("late"))
        rig.engine.installedTimeline = fullTake // the clip's preview is still building
        rig.canvas.renderContent()
        let clip = try #require(rig.model.renderTimeline)
        try #require(clip != fullTake)

        // The hand rests at 2 s on the clip's ruler, about 42 s in the take.
        let source = clip.sourceTime(2)
        try #require(abs(source - 42) < 0.5 && abs(fullTake.mapTime(source) - 2) > 30, "the two clocks are far apart here")
        try rig.down(rig.rulerPoint(2))
        #expect(abs(rig.model.playhead - 2) < 0.05, "the needle shows the clip's own time")
        #expect(abs(rig.model.sourceTime - source) < 0.05)
        try #require(await rig.engine.waitForStartCount(1))
        #expect(abs(rig.engine.calls[0].edited - fullTake.mapTime(source)) < 0.05, "only the seek goes onto the installed preview")

        // The clip's preview installs and its clock reports the carried place; no pointer event follows.
        rig.engine.installedTimeline = clip
        rig.engine.tick(edited: 2)
        #expect(await rig.handled())
        #expect(abs(rig.model.playhead - 2) < 0.05 && abs(rig.model.sourceTime - source) < 0.05)
    }

    @Test(.timeLimit(.minutes(1))) func overviewScrubMovesNeedleEveryDragCoalescesAndLandsExactOnMouseUp() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        let engine = rig.engine, model = rig.model, canvas = rig.canvas

        let startSource = 5.0
        try rig.down(rig.overviewPoint(source: startSource))
        #expect(abs(model.sourceTime - startSource) < 0.25)
        try #require(await engine.waitForStartCount(1))
        #expect(engine.calls[0].exact == false)

        let dragSources = (1...8).map { 8.0 + Double($0) * 4.0 } // 12 .. 40
        for source in dragSources {
            try rig.drag(rig.overviewPoint(source: source))
            #expect(abs(model.sourceTime - source) < 0.25, "Overview drag must move sourceTime on every event (\(source))")
            #expect(abs(Double(canvas.overlay.overviewPlayhead.transform.m41) - Double(canvas.overview.x(source))) < 2.0)
        }
        #expect(engine.calls.count == 1)

        // Release at the final source time while seek #0 is still in flight: the exact seek starts at once.
        let finalSource = 44.0
        try rig.up(rig.overviewPoint(source: finalSource))
        #expect(abs(model.sourceTime - finalSource) < 0.25)
        try #require(await engine.waitForStartCount(2))
        #expect(engine.maxInFlight == 2, "Mouse-up's exact seek overtakes the coarse seek in flight")
        #expect(engine.calls[1].exact == true, "Overview mouse-up must land with an exact seek")
        let expectedEdited = try #require(model.renderTimeline).mapTime(finalSource)
        #expect(abs(engine.calls[1].edited - expectedEdited) < 0.25)

        // This time the exact seek lands first and the superseded coarse one after it.
        engine.release(1)
        try #require(await engine.waitForCompletions(1))
        engine.release(0)
        try #require(await engine.waitForCompletions(2))
        #expect(await rig.handled())
        #expect(engine.calls.count == 2)
        #expect(abs(model.sourceTime - finalSource) < 0.25, "A coarse seek finishing after the landing changes nothing")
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
        var finished = 0
        controller.seekPlayerForTest = { _, _, tolerance in
            recordedTolerances.append(tolerance)
            await withCheckedContinuation { gates.append($0) }
            finished += 1
            return true
        }
        defer { let pending = gates; gates.removeAll(); pending.forEach { $0.resume() } }
        func waitForSeeks(_ n: Int) async -> Bool {
            await TestDeadline.until(timeout: .seconds(30)) { recordedTolerances.count >= n }
        }

        _ = NSApplication.shared
        let canvas = TimelineCanvasView(model: model)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1056, height: TimelineMetrics.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()
        canvas.renderContent()
        defer { canvas.tearDown(); window.close() }
        func event(_ type: NSEvent.EventType, _ t: Double) throws -> NSEvent {
            let point = NSPoint(x: canvas.headerWidth + canvas.viewport.x(t), y: canvas.rulerRow.y + 12)
            return try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: canvas.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        canvas.mouseDown(with: try event(.leftMouseDown, 1.0))
        try #require(await waitForSeeks(1))
        canvas.mouseDragged(with: try event(.leftMouseDragged, 2.0))
        canvas.mouseDragged(with: try event(.leftMouseDragged, 3.0))
        canvas.mouseUp(with: try event(.leftMouseUp, 3.5))
        #expect(recordedTolerances.count == 1)
        #expect(recordedTolerances[0] == CMTime(seconds: 0.1, preferredTimescale: 600), "Scrubbing uses ±0.1 s tolerance")

        try #require(!gates.isEmpty)
        gates.removeFirst().resume()
        try #require(await waitForSeeks(2))
        #expect(recordedTolerances[1] == .zero, "Mouse-up uses zero tolerance for exact landing")
        try #require(!gates.isEmpty)
        gates.removeFirst().resume()
        try #require(await TestDeadline.until(timeout: .seconds(30)) { finished == 2 })
        #expect(recordedTolerances.count == 2)
    }
}
#endif
