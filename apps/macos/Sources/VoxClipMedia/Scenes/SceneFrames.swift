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
    /// One key per group (`input.groups`), each drawn as a small scene of its own; none when the helper is unavailable.
    public let keys: [SceneFrameKey]
    /// Why the scene couldn't be shown when the composition was made (this Mac's OK, the folder, the helper), in words.
    private let blocked: String?
    /// Groups whose page broke a limit, by key, with the reason: in this process, for every composition that draws them.
    private static let broken = Mutex<[String: String]>([:])
    let layers: [SceneLayer]
    let forPreview: Bool
    private let helper: URL?
    private let recordings: [Masked]
    private let timeline: RenderTimeline
    private let speed: ClipSpeedTiming
    private let leases: (frames: [CacheKeyLease], masks: [CacheKeyLease])
    /// Frames drawn alone for stills (look change 2), never written as chunks: the newest few, by rendered frame.
    private let loose = Mutex<(frames: [Int: [SceneLayer: SceneStoredFrame]], order: [Int])>(([:], []))
    static let looseFrames = 4

    /// A recording's masks and where its pictures sit on the project's source clock.
    struct Masked {
        let key: String
        let start: Double
        let end: Double
        let masks: PersonMasks
    }

    private init(input: SceneRenderInput, store: SceneFrameStore, keys: [SceneFrameKey], forPreview: Bool, helper: URL?,
                 recordings: [Masked], timeline: RenderTimeline, speed: ClipSpeedTiming, masksLeases: [CacheKeyLease], blocked: String? = nil) {
        self.input = input; self.store = store; self.keys = keys; self.forPreview = forPreview; self.helper = helper; self.blocked = blocked
        self.recordings = recordings; self.timeline = timeline; self.speed = speed
        layers = input.layers.map(Self.layer)
        leases = (keys.map { store.retain($0.value) }, masksLeases)
    }

    static let needsOK = "This clip's graphics need your OK before VoxClip draws them."

    static func layer(_ layer: ProjectScene.Layer) -> SceneLayer {
        switch layer { case .under: .under; case .behind: .behind; case .front: .front }
    }

    /// Whether the person masks matter: only `under` and `behind` go behind the person.
    var needsMasks: Bool { layers.contains(.under) || layers.contains(.behind) }

    /// Why the scene can't be shown, in words, or nil (look change 4): not allowed on this Mac yet, its folder missing or
    /// changed, the helper unavailable, or a page that broke a limit. The clip then plays exactly as without a scene:
    /// no layers, its captions as always. Frames still on their way are no such reason.
    public var problem: String? {
        if let blocked { return blocked }
        let broken = Self.broken.withLock { $0 }
        return keys.lazy.compactMap { broken[$0.value] }.first
    }

    /// Notes that the page of `key` broke a limit (or its helper could not start), for every composition of it.
    static func noteBroken(_ key: SceneFrameKey, _ error: SceneError) {
        guard error.isLimit || { if case .helperUnavailable = error { true } else { false } }() else { return }
        broken.withLock { $0[key.value] = error.description }
    }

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
        catch let error as SceneError {
            // A preview plays as without the scene and says why; an export fails here.
            guard request.forPreview else { throw VoxClipError.exportFailed(error.description) }
            return SceneFrames(input: input, store: SceneFrameStore(cache: input.cache), keys: [], forPreview: true, helper: nil,
                               recordings: [], timeline: request.timeline, speed: request.speedTiming, masksLeases: [], blocked: error.description)
        }
        let assets = SceneAssets(root: input.folder.deletingLastPathComponent())
        var blocked: String?
        if !assets.isAllowed(input.asset) { blocked = Self.needsOK }
        else { do { _ = try assets.checkRemembered(input.asset) } catch let problem as SceneAssetProblem { blocked = problem.description } }
        // A group's key knows nothing of where the group lies in the clip (look change 1).
        let keys = input.groups.map { group in
            SceneFrameKey(asset: input.asset, data: group.data, width: input.width, height: input.height, fps: input.fps,
                          frameCount: group.frames.count, layers: input.layers.map(Self.layer), helper: identity)
        }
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
        return SceneFrames(input: input, store: SceneFrameStore(cache: input.cache), keys: keys, forPreview: request.forPreview,
                           helper: helper, recordings: recordings, timeline: request.timeline, speed: request.speedTiming, masksLeases: leases,
                           blocked: blocked)
    }

    // MARK: Preparing

    /// Draws every missing frame and makes every missing person mask of the scene, reporting 0…1; with `still`, only
    /// what rendered frame `still` needs: that one frame, unless its chunk is drawn, kept in memory for the still and
    /// never written (look change 2), and its own mask. Each group is drawn by a session of its own, one after another. First checks this Mac's permission and the folder against its digest. Cancel the task
    /// to stop; what was made stays. Errors are plain words: a broken limit, a second helper crash, a missing or changed
    /// folder.
    @discardableResult
    public func prepare(still: Int? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> ScenePrepareStats {
        let started = Date()
        var stats = ScenePrepareStats()
        if let still, !input.shows(still) { progress?(1); return stats }
        let frames = still.map { [$0..<($0 + 1)] } ?? input.frames
        guard let helper else { throw VoxClipError.exportFailed(blocked ?? "The scene helper could not start.") }
        if let broken = problem, blocked == nil { throw VoxClipError.exportFailed(broken) }
        let assets = SceneAssets(root: input.folder.deletingLastPathComponent())
        guard assets.isAllowed(input.asset) else { throw VoxClipError.exportFailed(Self.needsOK) }
        do { _ = try assets.check(input.asset) } catch let problem as SceneAssetProblem { throw VoxClipError.exportFailed(problem.description) }
        // A job always holds every frame of its group, so each chunk is drawn whole.
        let jobs = zip(input.groups, keys).map { group, key in SceneDrawJob(key: key, folder: input.folder, frames: [0..<group.frames.count]) }
        let drawShare = needsMasks ? 0.5 : 1.0
        if let still, let g = input.group(of: still) {
            do { try await drawAlone(still, job: jobs[g], local: still - input.groups[g].frames.lowerBound, helper: helper, stats: &stats) }
            catch let error as SceneError { Self.noteBroken(jobs[g].key, error); throw VoxClipError.exportFailed(error.description) }
            progress?(drawShare)
        } else {
            let queue = SceneDrawQueue(store: store, helper: { [helper] in helper })
            let views = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 4))
            let total = Double(jobs.reduce(0) { $0 + $1.key.frameCount })
            var done = 0.0
            for job in jobs {
                let share = Double(job.key.frameCount) / max(1, total), base = done
                do { try await queue.draw(job, views: views) { p in progress?((base + p.fraction * share) * drawShare) } }
                catch let error as SceneError { Self.noteBroken(job.key, error); throw VoxClipError.exportFailed(error.description) }
                done += share
            }
            stats.framesDrawn = queue.drawnFrames.withLock { $0 }
            stats.groupsDrawn = queue.drawnJobs.withLock { $0 }
            stats.sessionOpenSeconds = queue.openSeconds.withLock { $0 }
        }
        guard needsMasks else { progress?(1); stats.seconds = Date().timeIntervalSince(started); return stats }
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
        stats.seconds = Date().timeIntervalSince(started)
        return stats
    }

    /// Draws rendered frame `n` (frame `local` of `job`) by itself for a still, unless its chunk is drawn or it was drawn
    /// alone already: the same bytes a chunk would hold, kept in memory only.
    private func drawAlone(_ n: Int, job: SceneDrawJob, local: Int, helper: URL, stats: inout ScenePrepareStats) async throws {
        let chunk = local / SceneFrameStore.framesPerFile
        guard job.key.layers.contains(where: { !store.hasChunk(job.key.value, $0, chunk: chunk) }),
              loose.withLock({ $0.frames[n] }) == nil else { return }
        let opening = Date()
        let session = try await SceneSession.open(job.spec, helper: helper)
        stats.sessionOpenSeconds.append(Date().timeIntervalSince(opening))
        do {
            let buffers = try job.key.layers.map { _ in
                guard let buffer = SceneSession.makeBuffer(width: job.key.width, height: job.key.height) else { throw SceneError.invalidRequest("out of memory") }
                return buffer
            }
            _ = try await session.render(frame: local, layers: job.key.layers, into: buffers)
            var frames: [SceneLayer: SceneStoredFrame] = [:]
            for (layer, buffer) in zip(job.key.layers, buffers) { frames[layer] = try SceneFrameChunk.stored(buffer) }
            loose.withLock { kept in
                kept.frames[n] = frames
                kept.order.append(n)
                while kept.order.count > Self.looseFrames { kept.frames.removeValue(forKey: kept.order.removeFirst()) }
            }
            stats.framesDrawn += 1
            stats.groupsDrawn = 1
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }

    // MARK: Reading (the compositor)

    /// The rendered frame a composition time shows, when it is inside a beat, the render has the scene's shape and the
    /// scene can be shown (`problem`); nil otherwise, and the frame is then exactly as without a scene.
    func frame(at time: CMTime, size: CGSize) -> Int? {
        guard problem == nil, SceneRenderInput.shape(of: PixelSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))) == input.shape else {
            return nil
        }
        let n = Int(ClipGrain.frameIndex(renderedSeconds: max(0, time.seconds), fps: input.fps))
        return input.shows(n) ? n : nil
    }

    /// Whether VoxClip's own captions stay out of the frame at composition time `time` (look change 3): only inside a
    /// beat of a scene that draws its words itself. Outside the beats they show as always.
    func hidesCaptions(at time: CMTime, size: CGSize) -> Bool {
        input.captions == .hidden && frame(at: time, size: size) != nil
    }

    enum LayerImage {
        case none
        case missing
        case image(CIImage)
    }

    /// One layer of frame `n` as a premultiplied picture over `output` (code values, no colour management), scaled from
    /// the size it was drawn at.
    func image(_ layer: SceneLayer, frame n: Int, output: CGSize) -> LayerImage {
        guard layers.contains(layer), let g = input.group(of: n), keys.indices.contains(g) else { return .none }
        switch store.frame(keys[g].value, layer, n - input.groups[g].frames.lowerBound) ?? loose.withLock({ $0.frames[n]?[layer] }) {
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

/// What a `SceneFrames.prepare` did: frames and groups drawn, how long each helper session took to open, in all.
public struct ScenePrepareStats: Sendable, Equatable, CustomStringConvertible {
    public var framesDrawn = 0
    public var groupsDrawn = 0
    public var sessionOpenSeconds: [Double] = []
    public var seconds = 0.0
    public init() {}
    public var description: String { "\(framesDrawn) frames in \(groupsDrawn) groups, \(sessionOpenSeconds.count) sessions" }
}
