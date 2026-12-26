import Foundation
import AVFoundation
import VoxClipCore

/// The item, including AVFoundation's outstanding callbacks, owns its staged audio lease.
final class LeasedPlayerItem: AVPlayerItem {
    let renderGraph: RenderGraph
    init(graph: RenderGraph) {
        renderGraph = graph
        super.init(asset: graph.composition, automaticallyLoadedAssetKeys: nil)
    }
}

/// Preview on the source-preserving edited clock; architecture §5.5.
@MainActor public final class PreviewPlayerController: PreviewEngine {
    private struct SeekTarget {
        let origin: RenderTimeline
        let time: Double
        var inFlight = true
        var replacement: Task<Bool, Never>?

        func position(on timeline: RenderTimeline) -> Double { origin.seekTime(time, on: timeline) }
    }

    public let player = AVPlayer()
    public let events: AsyncStream<PreviewEvent>
    public private(set) var isPlaying = false
    public private(set) var editedTime: Double = 0
    public var installedTimeline: RenderTimeline? { request?.timeline }
    /// Counts every composition installed or removed, so a caller can tell its own install is still the one showing.
    public private(set) var installs = 0
    public var musicDuckingGainsDb: [Double]? {
        (player.currentItem as? LeasedPlayerItem)?.renderGraph.musicLease?.duckingGainsDb
    }
    private let continuation: AsyncStream<PreviewEvent>.Continuation
    private var request: RenderRequest?
    public var installedRecordings: [RenderRecording]? { request?.recordings }
    private var observer: Any?
    private var revision: UInt64 = 0
    private var seekRevision: UInt64 = 0
    private var seekTarget: SeekTarget?
    private var playbackRevision: UInt64 = 0
    private var lastCaptionUpdate: ContinuousClock.Instant?
    private let builder: CompositionBuilder
    /// The current item's compositor failures, kept for caption-only updates of the same item.
    private var failures: PreviewFrameFailures?
    /// The current item's status, watched so a failed item is reported even while paused.
    private var statusObservation: NSKeyValueObservation?
    /// The item whose failure was reported: one `.failed` per loaded item (design.md §5.4.4 g).
    private var reportedItem: ObjectIdentifier?
    /// Makes what the installed scene lacks while the preview is paused, and says how far it is (doc/spec/scenes.md
    /// section 18).
    let sceneDrawer = ScenePreviewDrawer()
    /// What the clip's scene shows now; each change is also sent as `.scene`.
    public var sceneState: PreviewSceneState { sceneDrawer.state }
    #if DEBUG
    /// Tests: how often a paused picture was composed again for its scene.
    private(set) var sceneRecomposesForTest = 0
    var beforeBuildForTest: (@MainActor (RenderRequest) async -> Void)?
    var seekPlayerForTest: (@MainActor (AVPlayer, CMTime, CMTime) async -> Bool)?
    var sleepForTest: (@MainActor (Duration) async throws -> Void)?
    #endif

    public convenience init() { self.init(builder: CompositionBuilder()) }
    init(builder: CompositionBuilder) {
        self.builder = builder
        // Tests play real previews; they must never sound through the speakers.
        player.isMuted = TestProcess.isRunning
        // A failure must not be pushed out by the clock's ticks before the editor reads it.
        let stream = AsyncStream<PreviewEvent>.makeStream(bufferingPolicy: .bufferingNewest(8))
        events = stream.stream; continuation = stream.continuation
        sceneDrawer.onState = { [continuation] state in continuation.yield(.scene(state)) }
        sceneDrawer.onDrawn = { [weak self] scene, frames in self?.recompose(scene, frames) ?? false }
    }

    public func load(_ request: RenderRequest) async throws {
        revision &+= 1
        try await apply(request, revision: revision, carryingPosition: false)
    }

    private func apply(_ request: RenderRequest, revision current: UInt64, carryingPosition: Bool) async throws {
        var preview = request; preview.forPreview = true
        let box = WeakItem()
        let failures = PreviewFrameFailures { [weak self] reason in
            Task { @MainActor in self?.compositorFailed(reason, item: box) }
        }
        #if DEBUG
        await beforeBuildForTest?(preview)
        #endif
        let graph = try await builder.build(preview, previewFailures: failures)
        try Task.checkCancellation()
        guard current == revision else { return }
        let carried: Double?
        if carryingPosition {
            carried = seekTarget?.position(on: preview.timeline) ?? self.request?.timeline.carry(editedTime, to: preview.timeline)
        } else {
            seekRevision &+= 1
            seekTarget = nil
            carried = nil
        }
        let rate = player.rate, playback = playbackRevision
        let item = LeasedPlayerItem(graph: graph)
        box.item = item
        item.videoComposition = graph.videoComposition; item.audioMix = graph.audioMix
        player.replaceCurrentItem(with: item)
        // A new item may reuse a freed item's address: its own failure must still be reported.
        self.failures = failures; reportedItem = nil
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in self?.itemFailed(item) }
        }
        self.request = preview; installs &+= 1; editedTime = 0
        sceneDrawer.show(graph.scene, madeFor: preview.sceneMadeFor,
                         paused: rate != 0 ? nil : Self.renderedFrame(preview.speedTiming.rendered(carried ?? 0), preview))
        if observer == nil {
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
                MainActor.assumeIsolated {
                    guard let self, let request = self.request, time.isNumeric else { return }
                    // The player runs on the rendered clock; the editor reads 1× edited time (design.md §6.9).
                    self.editedTime = min(request.timeline.duration, max(0, request.speedTiming.edited(time.seconds)))
                    self.continuation.yield(.time(edited: self.editedTime, source: request.timeline.sourceTime(self.editedTime)))
                    let playing = self.player.rate != 0
                    if self.isPlaying != playing {
                        self.isPlaying = playing; self.continuation.yield(.playing(playing))
                        // However playing started or stopped (its end), the scene's drawing waits or goes on with it.
                        if playing { self.sceneDrawer.play() }
                        else { self.sceneDrawer.pause(at: Self.renderedFrame(time.seconds, request)) }
                    }
                    if let item = self.player.currentItem, item.status == .failed { self.itemFailed(item) }
                }
            }
        }
        if let carried {
            let currentSeek = seekRevision
            let landing = Task { await seekInstalled(to: carried, exact: true, item: item, revision: currentSeek) }
            seekTarget?.replacement = landing
            _ = await landing.value
            if currentSeek == seekRevision, player.currentItem === item, seekTarget?.inFlight == false { seekTarget = nil }
            try Task.checkCancellation()
            guard current == revision, player.currentItem === item, !Task.isCancelled else { return }
            if rate != 0, playback == playbackRevision { player.rate = rate; isPlaying = true }
        }
    }

    public func update(_ request: RenderRequest) async throws {
        try await update(request, debounce: .milliseconds(150))
    }

    public func update(_ request: RenderRequest, debounce: Duration) async throws {
        try VoiceLabRenderPreflight.validate(request)
        guard let old = self.request else { try await load(request); return }
        revision &+= 1
        let current = revision
        if let item = player.currentItem, canReuseComposition(old, request, item: item) {
            if let lastCaptionUpdate {
                let remaining = Duration.milliseconds(34) - lastCaptionUpdate.duration(to: .now)
                if remaining > .zero { try await Task.sleep(for: remaining) }
            }
            guard current == revision,
                  let instruction = item.videoComposition?.instructions.first as? RenderInstruction else { return }
            var preview = request; preview.forPreview = true
            // The spans carry each part's crop (a one-recording story's face crops): instructions rebuilt without
            // them would fall back to the clip's crop for every part. The item's scene is the same scene (checked
            // above) and keeps its leases.
            item.videoComposition = try builder.makeVideoComposition(preview, trackID: instruction.sourceTrackID,
                duration: CMTime(value: request.timeline.outputSamples, timescale: Int32(request.timeline.sampleRate)),
                orientation: instruction.orientation, videoSpans: try CompositionVideoSpan.build(preview),
                recordingLogProfiles: instruction.recordingLogProfiles, previewFailures: failures,
                scene: (item as? LeasedPlayerItem)?.renderGraph.scene)
            self.request = preview; installs &+= 1
            lastCaptionUpdate = .now
            return
        }
        if debounce > .zero {
            try await sleepForUpdate(debounce)
            guard current == revision else { return }
        }
        try await apply(request, revision: current, carryingPosition: true)
    }

    private func sleepForUpdate(_ duration: Duration) async throws {
        #if DEBUG
        if let sleepForTest { try await sleepForTest(duration); return }
        #endif
        try await Task.sleep(for: duration)
    }

    /// Caption-only updates may reuse an ordinary source composition. Layered and
    /// synthetic compositions retain prepared tracks, framing spans and leases. Several recordings keep per-recording
    /// video spans and gains in the audio mix, so a level change without a timeline change still rebuilds. Part crops
    /// only shape the instructions, which the reuse path rebuilds from the new request's spans. A scene is reused only
    /// unchanged (its keys, masks and leases belong to the item), and so is what it says of the shapes it was made for;
    /// any change to it builds a new item.
    private func canReuseComposition(_ old: RenderRequest, _ next: RenderRequest, item: AVPlayerItem) -> Bool {
        guard old.scene == next.scene, old.sceneMadeFor == next.sceneMadeFor, old.contextDemo == nil, next.contextDemo == nil, old.footage.isEmpty, next.footage.isEmpty,
              old.recordings.isEmpty, next.recordings.isEmpty,
              old.voiceLab?.prepared.outputPlan.requiresSyntheticRendering != true,
              next.voiceLab?.prepared.outputPlan.requiresSyntheticRendering != true,
              let leased = item as? LeasedPlayerItem, leased.renderGraph.contextDemoLease == nil else { return false }
        return old.sourceURL == next.sourceURL && old.sourceContentKey == next.sourceContentKey &&
            old.timeline == next.timeline && old.voiceLab == next.voiceLab && old.output == next.output &&
            old.motionCues == next.motionCues && old.motionClipID == next.motionClipID &&
            old.reduceMotion == next.reduceMotion && old.music == next.music && old.clipControls == next.clipControls
    }

    public func seek(to editedTime: Double, exact: Bool) async throws {
        guard let installedTimeline else { return }
        try await seek(to: editedTime, on: installedTimeline, exact: exact)
    }

    public func seek(to editedTime: Double, on timeline: RenderTimeline, exact: Bool) async throws {
        guard let installedTimeline, let firstItem = player.currentItem, editedTime.isFinite else { return }
        try Task.checkCancellation()
        seekRevision &+= 1
        let current = seekRevision
        let target = SeekTarget(origin: timeline, time: editedTime)
        seekTarget = target
        var item = firstItem
        var landed = false
        defer {
            if current == seekRevision {
                if landed, item === firstItem, timeline != installedTimeline { seekTarget?.inFlight = false }
                else { seekTarget = nil }
            }
        }

        let position = target.position(on: installedTimeline)
        var finished = await seekInstalled(to: position, exact: exact, item: item, revision: current)
        while player.currentItem !== item {
            try Task.checkCancellation()
            guard current == seekRevision, let replacement = seekTarget?.replacement,
                  let nextItem = player.currentItem else { throw CancellationError() }
            item = nextItem
            finished = await replacement.value
        }
        try Task.checkCancellation()
        guard finished, current == seekRevision else { throw CancellationError() }
        landed = true
    }

    private func seekInstalled(to editedTime: Double, exact: Bool, item: AVPlayerItem, revision current: UInt64) async -> Bool {
        guard let request, current == seekRevision, player.currentItem === item, !Task.isCancelled else { return false }
        let time = min(request.timeline.duration, max(0, editedTime))
        self.editedTime = time
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
        // A whole sample, without CMTime's mark that it was rounded: at a speed other than 1, AVPlayer played on from some
        // marked times (0.5 s at 1.1×) with the sound alone and the picture frozen.
        let rounded = CMTime(seconds: request.speedTiming.rendered(time), preferredTimescale: Int32(request.timeline.sampleRate))
        let landing = CMTime(value: rounded.value, timescale: rounded.timescale)
        let finished = await seekPlayer(to: landing, tolerance: tolerance)
        guard finished, current == seekRevision, player.currentItem === item, !Task.isCancelled else { return false }
        self.editedTime = time
        continuation.yield(.time(edited: time, source: request.timeline.sourceTime(time)))
        // The picture is where the player landed (review 4b, 12): an exact seek on the whole sample it was given (CMTime
        // cuts 0.999996 s to sample 47,999, frame 29, the frame the player shows), a tolerant one where the player stopped.
        if player.rate == 0 { sceneDrawer.pause(at: Self.renderedFrame(exact ? landing.seconds : player.currentTime().seconds, request)) }
        return true
    }

    private func seekPlayer(to time: CMTime, tolerance: CMTime) async -> Bool {
        #if DEBUG
        if let seekPlayerForTest { return await seekPlayerForTest(player, time, tolerance) }
        #endif
        return await player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }
    /// The frame the viewer shows, for Picture's tiles and previews (looks spec 2026-11-28, section 7): captured through the
    /// current item's own composition at the player's time, without presenting, seeking or reloading anything. Nil with
    /// no item.
    public func stillFrame() async throws -> ClipStillFrame? {
        guard let capture = stillCapture() else { return nil }
        return try await capture()
    }

    /// A capture of the current item's frame at `renderedSeconds`, or at the player's time when nil.
    public func stillCapture(at renderedSeconds: Double? = nil) -> (@MainActor () async throws -> ClipStillFrame)? {
        guard let item = player.currentItem, let composition = item.videoComposition else { return nil }
        let seconds = renderedSeconds ?? player.currentTime().seconds
        guard seconds.isFinite else { return nil }
        return { try await ClipStillFrame.capture(item.asset, videoComposition: composition, renderedSeconds: seconds) }
    }
    public func play() {
        guard player.currentItem != nil else { return }
        playbackRevision &+= 1; player.play(); isPlaying = true; continuation.yield(.playing(true))
        sceneDrawer.play()
    }
    public func pause() {
        playbackRevision &+= 1; player.pause(); isPlaying = false; continuation.yield(.playing(false))
        if let request { sceneDrawer.pause(at: Self.renderedFrame(player.currentTime().seconds, request)) }
    }

    /// The rendered frame a paused player shows at `renderedSeconds`: the one that contains it, held to the last frame the
    /// render writes, so a pause at the very end is its last picture (`RenderFrames`).
    static func renderedFrame(_ renderedSeconds: Double, _ request: RenderRequest) -> Int {
        RenderFrames.frame(at: renderedSeconds, fps: request.output.fps, count: request.frameCount)
    }

    /// The scene drew rendered `frames`: a paused picture among them is composed again by setting the item's video
    /// composition again (a copy with the same instructions). A seek to the player's own time is no change to AVPlayer
    /// and composes nothing (probed 2026-12-26: no new picture in 5 s); a copy composes at once and the playhead stays.
    /// A seek of the user's own on its way composes the picture anyway.
    /// True when the paused picture was composed again; false when there is none of `frames` to compose, or a seek is on
    /// its way (the drawer tries again where it lands).
    private func recompose(_ scene: SceneFrames, _ frames: Range<Int>) -> Bool {
        guard let item = player.currentItem as? LeasedPlayerItem, item.renderGraph.scene === scene, player.rate == 0,
              seekTarget == nil, let composition = item.videoComposition?.mutableCopy() as? AVVideoComposition else { return false }
        let now = player.currentTime()
        guard now.isNumeric, frames.contains(RenderFrames.frame(at: now.seconds, fps: scene.input.fps, count: scene.input.frameCount)) else { return false }
        #if DEBUG
        sceneRecomposesForTest += 1
        #endif
        item.videoComposition = composition
        return true
    }
    public func cancelPendingSeek() {
        guard let seekTarget else { return }
        seekRevision &+= 1
        self.seekTarget = nil
        seekTarget.replacement?.cancel()
        player.currentItem?.cancelPendingSeeks()
        let time = player.currentTime()
        if let request, time.isNumeric {
            editedTime = min(request.timeline.duration, max(0, request.speedTiming.edited(time.seconds)))
            if player.rate == 0 { sceneDrawer.pause(at: Self.renderedFrame(time.seconds, request)) }
        }
    }
    public func close() {
        revision &+= 1; playbackRevision &+= 1; seekRevision &+= 1
        seekTarget = nil
        statusObservation = nil; failures = nil; reportedItem = nil
        player.pause(); player.replaceCurrentItem(with: nil); request = nil; installs &+= 1; isPlaying = false; editedTime = 0
        sceneDrawer.close()
        if let observer { player.removeTimeObserver(observer); self.observer = nil }
        lastCaptionUpdate = nil
        continuation.yield(.playing(false))
    }

    /// The current item's compositor could not draw a frame, or drew it without an overlay: reported once per item.
    private func compositorFailed(_ reason: PreviewFailureReason, item box: WeakItem) {
        guard let item = box.item, item === player.currentItem else { return }
        report(item, .failed(.decodeFailed("Preview frames failed"), reason: reason))
    }

    /// The current item failed as a whole (its status, watched and polled): reported once per item.
    private func itemFailed(_ item: AVPlayerItem) {
        guard item === player.currentItem else { return }
        report(item, .failed(.decodeFailed(item.error?.localizedDescription ?? "Preview failed")))
    }

    private func report(_ item: AVPlayerItem, _ event: PreviewEvent) {
        let id = ObjectIdentifier(item)
        guard reportedItem != id else { return }
        reportedItem = id
        continuation.yield(event)
    }
}

/// The item a compositor failure belongs to, filled in once the item exists; the compositor never retains it.
private final class WeakItem: @unchecked Sendable {
    weak var item: AVPlayerItem?
}
