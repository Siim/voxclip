import AVFoundation
import CoreImage
import Foundation
import Synchronization
import VoxClipCore
import VoxClipSceneClient

/// One composition's scene (doc/spec/scenes.md section 18): the drawn frames it reads, the person masks its `under` and
/// `behind` layers need, and the leases that keep both from the cache's cleaning while the composition lives (a preview
/// item, an export, a still). Preview draws what the cache has; an export draws every missing frame and mask first
/// (`prepare`) and then fails on anything missing, so it is complete or it fails.
///
/// Thread safety: the compositor reads from its render queue while `prepare` writes; reads never block on drawing.
public final class SceneFrames: @unchecked Sendable {
    public let input: SceneRenderInput
    public let store: SceneFrameStore
    public let key: SceneFrameKey
    let layers: [SceneLayer]
    let forPreview: Bool
    private let helper: URL
    private let recordings: [Masked]
    private let timeline: RenderTimeline
    private let speed: ClipSpeedTiming
    private let leases: (frames: SceneFrameLease, masks: [CacheKeyLease])

    /// A recording's masks and where its pictures sit on the project's source clock.
    struct Masked {
        let key: String
        let start: Double
        let end: Double
        let masks: PersonMasks
    }

    private init(input: SceneRenderInput, store: SceneFrameStore, key: SceneFrameKey, forPreview: Bool, helper: URL,
                 recordings: [Masked], timeline: RenderTimeline, speed: ClipSpeedTiming, masksLeases: [CacheKeyLease]) {
        self.input = input; self.store = store; self.key = key; self.forPreview = forPreview; self.helper = helper
        self.recordings = recordings; self.timeline = timeline; self.speed = speed
        layers = input.layers.map(Self.layer)
        leases = (store.retain(key.value), masksLeases)
    }

    static func layer(_ layer: ProjectScene.Layer) -> SceneLayer {
        switch layer { case .under: .under; case .behind: .behind; case .front: .front }
    }

    /// Whether the person masks matter: only `under` and `behind` go behind the person.
    var needsMasks: Bool { layers.contains(.under) || layers.contains(.behind) }

    /// The scene of a render, or nil without one. An export that can't use its scene fails here in plain words; a preview
    /// plays without it.
    static func make(_ request: RenderRequest, helper: () throws -> URL = { try SceneHelper.locate() }) async throws -> SceneFrames? {
        guard let input = request.scene else { return nil }
        do { return try await make(input, request: request, helper: helper) } catch {
            if request.forPreview { return nil }
            throw error
        }
    }

    private static func make(_ input: SceneRenderInput, request: RenderRequest, helper locate: () throws -> URL) async throws -> SceneFrames {
        let helper: URL, identity: SceneHelperIdentity
        do { helper = try locate(); identity = try SceneHelperIdentity.of(helper) }
        catch let error as SceneError { throw VoxClipError.exportFailed(error.description) }
        let key = SceneFrameKey(asset: input.asset, data: input.data, width: input.width, height: input.height, fps: input.fps,
                                frameCount: input.frameCount, layers: input.layers.map(Self.layer), helper: identity)
        let registry = CacheKeyRegistry.shared(cache: input.cache)
        var recordings: [Masked] = [], leases: [CacheKeyLease] = []
        if input.layers.contains(where: { $0 != .front }) {
            let rate = request.timeline.sampleRate
            let sources: [(key: String?, url: URL, start: Double, end: Double)] = request.recordings.isEmpty
                ? [(request.sourceContentKey, request.sourceURL, 0, .infinity)]
                : request.recordings.map { ($0.key, $0.url, Double($0.region.offsetSamples) / rate, Double($0.region.endSample) / rate) }
            for source in sources {
                guard let contentKey = source.key, let folder = PersonMasks.cacheFolder(contentKey: contentKey, cache: input.cache, create: true) else {
                    throw VoxClipError.exportFailed("The person masks of this recording can't be kept in the cache.")
                }
                leases.append(registry.leaseNow(contentKey))
                let masks: PersonMasks
                do { masks = try await PersonMasks.open(recording: source.url, contentKey: contentKey, folder: folder) }
                catch { throw VoxClipError.exportFailed("VoxClip could not read the recording for its person masks (\(error)).") }
                recordings.append(Masked(key: contentKey, start: source.start, end: source.end, masks: masks))
            }
        }
        return SceneFrames(input: input, store: SceneFrameStore(cache: input.cache), key: key, forPreview: request.forPreview,
                           helper: helper, recordings: recordings, timeline: request.timeline, speed: request.speedTiming, masksLeases: leases)
    }

    // MARK: Preparing

    /// Draws every missing frame and makes every missing person mask of the scene, reporting 0…1; with `still`, only
    /// what rendered frame `still` needs (its chunk, drawn whole, and its own mask). First checks this Mac's permission and
    /// the folder against its digest. Cancel the task to stop; what was made stays. Errors are plain words: a broken limit,
    /// a second helper crash, a missing or changed folder.
    public func prepare(still: Int? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if let still, !input.shows(still) { progress?(1); return }
        let frames = still.map { [$0..<($0 + 1)] } ?? input.frames
        let assets = SceneAssets(root: input.folder.deletingLastPathComponent())
        guard assets.isAllowed(input.asset) else {
            throw VoxClipError.exportFailed("This clip's graphics need your OK before VoxClip draws them.")
        }
        do { _ = try assets.check(input.asset) } catch let problem as SceneAssetProblem { throw VoxClipError.exportFailed(problem.description) }
        // The job always holds every frame inside a beat, so each chunk is drawn whole.
        let job = SceneDrawJob(key: key, folder: input.folder, frames: input.frames)
        let queue = SceneDrawQueue(store: store, helper: { [helper] in helper })
        let drawShare = needsMasks ? 0.5 : 1.0
        let views = still != nil ? 1 : max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 4))
        do {
            try await queue.draw(job, only: still.map { [$0 / SceneFrameStore.framesPerFile] }, views: views) { p in progress?(p.fraction * drawShare) }
        } catch let error as SceneError { throw VoxClipError.exportFailed(error.description) }
        guard needsMasks else { return }
        let ranges = input.sourceRanges(of: frames, timeline: timeline, speed: speed)
        for (i, recording) in recordings.enumerated() {
            let local = ranges.compactMap { range -> CMTimeRange? in
                let a = max(range.lowerBound, recording.start), b = min(range.upperBound, recording.end)
                guard b > a else { return nil }
                return CMTimeRange(start: CMTime(seconds: a - recording.start, preferredTimescale: 600_000),
                                   end: CMTime(seconds: b - recording.start, preferredTimescale: 600_000))
            }
            let share = (1 - drawShare) / Double(recordings.count)
            let base = drawShare + share * Double(i)
            do { _ = try await recording.masks.prepare(local) { p in progress?(base + share * p.fraction) } }
            catch let error as CancellationError { throw error }
            catch { throw VoxClipError.exportFailed("The person masks could not be made (\(error)).") }
        }
        progress?(1)
    }

    // MARK: Reading (the compositor)

    /// The rendered frame a composition time shows, when it is inside a beat and the render has the scene's shape.
    func frame(at time: CMTime, size: CGSize) -> Int? {
        guard SceneRenderInput.shape(of: PixelSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))) == input.shape else {
            return nil
        }
        let n = Int(ClipGrain.frameIndex(renderedSeconds: max(0, time.seconds), fps: input.fps))
        return input.shows(n) ? n : nil
    }

    enum LayerImage {
        case none
        case missing
        case image(CIImage)
    }

    /// One layer of frame `n` as a premultiplied picture over `output` (code values, no colour management), scaled from
    /// the size it was drawn at.
    func image(_ layer: SceneLayer, frame n: Int, output: CGSize) -> LayerImage {
        guard layers.contains(layer) else { return .none }
        switch store.frame(key.value, layer, n) {
        case nil: return .missing
        case .empty?: return .none
        case .pixels(let x, let y, let w, let h, let bytes)?:
            let picture = CIImage(bitmapData: bytes, bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .BGRA8, colorSpace: nil)
            var transform = CGAffineTransform(translationX: CGFloat(x), y: CGFloat(input.height - y - h))
            if output.width != CGFloat(input.width) || output.height != CGFloat(input.height) {
                transform = transform.concatenating(CGAffineTransform(scaleX: output.width / CGFloat(input.width), y: output.height / CGFloat(input.height)))
            }
            return .image(picture.transformed(by: transform))
        }
    }

    enum Person {
        /// The mask of the picture shown.
        case mask(PersonMaskFrame)
        /// Nobody is there, or no camera picture is shown: `behind` is simply on the video.
        case nobody
        /// Not made yet (preview only: an export makes it first).
        case notMade
    }

    /// The person in the camera picture at `sourceTime` (seconds on the project's source clock). An export that finds a
    /// mask not made (a damaged file, say) makes it again before it goes on; if that fails, the frame fails.
    func person(at sourceTime: Double) throws -> Person {
        guard let recording = recordings.first(where: { $0.start <= sourceTime && sourceTime < $0.end }) else { return .nobody }
        let time = CMTime(seconds: max(0, sourceTime - recording.start), preferredTimescale: 600_000)
        func lookup() -> Person? {
            switch recording.masks.mask(at: time) {
            case .mask(let frame): frame.hasPerson ? .mask(frame) : .nobody
            case .noPicture: .nobody
            case .notMade: nil
            }
        }
        if let found = lookup() { return found }
        if forPreview { return .notMade }
        guard Self.prepareNow(recording.masks, CMTimeRange(start: time, duration: CMTime(seconds: 1 / max(1, input.fps), preferredTimescale: 600_000))),
              let found = lookup() else {
            throw VoxClipError.exportFailed("The person mask at \(String(format: "%.2f", sourceTime)) s could not be made.")
        }
        return found
    }

    /// Makes masks for `range` and waits: an export's compositor queue may wait, preview's never does. The work runs on
    /// the masks' own queues, never this one.
    private static func prepareNow(_ masks: PersonMasks, _ range: CMTimeRange) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let made = Mutex(false)
        Task.detached(priority: .userInitiated) {
            if (try? await masks.prepare([range])) != nil { made.withLock { $0 = true } }
            done.signal()
        }
        return done.wait(timeout: .now() + 300) == .success && made.withLock { $0 }
    }
}
