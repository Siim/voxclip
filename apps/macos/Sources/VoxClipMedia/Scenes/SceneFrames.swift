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
    /// Why this composition's preview gave up on the scene (a page that crashed twice, masks that can't be made).
    private let gaveUp = Mutex<String?>(nil)
    let layers: [SceneLayer]
    let forPreview: Bool
    let helper: URL?
    private let recordings: [Masked]
    private let timeline: RenderTimeline
    private let speed: ClipSpeedTiming
    /// The render's effects: its freezes hold a picture (`pictureTime`).
    private let effects: ClipEffectsRenderInput?
    private let leases: (frames: [CacheKeyLease], masks: [CacheKeyLease])
    /// Frames drawn alone for stills (look change 2), never written as chunks: the newest few, by rendered frame.
    private let loose = Mutex<(frames: [Int: [SceneLayer: SceneStoredFrame]], order: [Int])>(([:], []))
    /// Told, from whichever thread read it (the compositor's among them), that a drawn chunk was damaged and is gone.
    private let damaged = Mutex<(@Sendable () -> Void)?>(nil)
    /// Rendered frames a preview composed without a layer or a mask they show (not drawn or not made then): composed again
    /// once they are there, whoever made them (review 4b, 15).
    private let lacking = Mutex<Set<Int>>([])
    static let looseFrames = 4

    /// A recording's masks and where its pictures sit on the project's source clock.
    struct Masked {
        let key: String
        let start: Double
        let end: Double
        let masks: PersonMasks
    }

    private init(input: SceneRenderInput, store: SceneFrameStore, keys: [SceneFrameKey], forPreview: Bool, helper: URL?,
                 recordings: [Masked], timeline: RenderTimeline, speed: ClipSpeedTiming, effects: ClipEffectsRenderInput?,
                 leases: (frames: [CacheKeyLease], masks: [CacheKeyLease]), blocked: String? = nil) {
        self.input = input; self.store = store; self.keys = keys; self.forPreview = forPreview; self.helper = helper; self.blocked = blocked
        self.recordings = recordings; self.timeline = timeline; self.speed = speed; self.effects = effects
        layers = input.layers.map(Self.layer)
        self.leases = leases
    }

    public static let needsOK = "This clip's graphics need your OK before VoxClip draws them."

    public static func layer(_ layer: ProjectScene.Layer) -> SceneLayer {
        switch layer { case .under: .under; case .behind: .behind; case .front: .front }
    }

    /// Whether the person masks matter: only `under` and `behind` go behind the person.
    var needsMasks: Bool { layers.contains(.under) || layers.contains(.behind) }

    /// Why the scene can't be shown, in words, or nil (look change 4): not allowed on this Mac yet, its folder missing or
    /// changed, the helper unavailable, or a page that broke a limit. A preview then plays exactly as without a scene:
    /// no layers, its captions as always. Frames still on their way are no such reason. A limit another composition broke
    /// is a preview's reason only: an export has what it prepared itself (review 4b, 5).
    public var problem: String? {
        if let blocked { return blocked }
        if let reason = gaveUp.withLock({ $0 }) { return reason }
        guard forPreview else { return nil }
        return Self.broken.withLock { broken -> String? in
            guard !broken.isEmpty else { return nil }
            for key in keys { if let reason = broken[key.value] { return reason } }
            return nil
        }
    }

    /// The preview stops showing this composition's scene, for `reason` (its own; another composition tries again).
    func giveUp(_ reason: String) { gaveUp.withLock { if $0 == nil { $0 = reason } } }

    /// The drawing job of each group: every frame of the group, so each chunk is drawn whole.
    var jobs: [SceneDrawJob] {
        zip(input.groups, keys).map { group, key in SceneDrawJob(key: key, folder: input.folder, frames: [0..<group.frames.count]) }
    }

    /// Notes that the page of `key` broke a limit (or its helper could not start), for every composition of it.
    static func noteBroken(_ key: SceneFrameKey, _ error: SceneError) {
        guard error.isLimit || { if case .helperUnavailable = error { true } else { false } }() else { return }
        broken.withLock { $0[key.value] = error.description }
    }

    /// Forgets that the page of `key` broke a limit, so the next composition of it tries again (tests).
    static func forgetBroken(_ key: SceneFrameKey) { _ = broken.withLock { $0.removeValue(forKey: key.value) } }

    /// The scene of a render, or nil without one. An export that can't use its scene fails here in plain words; a preview
    /// plays without it and says why (a person mask folder that can't be made, say).
    static func make(_ request: RenderRequest, helper: () throws -> URL = { try SceneHelper.locate() }) async throws -> SceneFrames? {
        guard let input = request.scene else { return nil }
        do { return try await make(input, request: request, helper: helper) } catch {
            guard request.forPreview, !(error is CancellationError) else { throw error }
            return blocked(input, request: request, reason: Self.words(error))
        }
    }

    /// A preview's scene that shows nothing, for `reason`.
    private static func blocked(_ input: SceneRenderInput, request: RenderRequest, reason: String) -> SceneFrames {
        SceneFrames(input: input, store: SceneFrameStore(cache: input.cache), keys: [], forPreview: true, helper: nil,
                    recordings: [], timeline: request.timeline, speed: request.speedTiming, effects: request.effects, leases: ([], []), blocked: reason)
    }

    /// An error's own words.
    static func words(_ error: any Error) -> String {
        if case .exportFailed(let message)? = error as? VoxClipError { return message }
        return (error as? SceneError)?.description ?? "\(error)"
    }

    /// Why the clip's graphics can't be in an export of `request`, in words, or nil when it has none or they can be
    /// drawn (`voxclip-cli check`, doc/spec/scenes.md section 18): no variant for the export's shape, the helper, this
    /// Mac's OK, the folder, a page that broke a limit here. Draws nothing.
    public static func exportProblem(_ request: RenderRequest, helper: () throws -> URL = { try SceneHelper.locate() }) async -> String? {
        guard request.scene != nil else {
            let shapes = request.sceneMadeFor.map(\.rawValue).joined(separator: " and ")
            return shapes.isEmpty ? nil : "This clip's graphics were made for \(shapes), so this export has none."
        }
        var export = request
        export.forPreview = false
        do {
            guard let frames = try await make(export, helper: helper), let problem = frames.problem else { return nil }
            return "This clip's graphics can't be drawn: \(problem)"
        } catch {
            return "This clip's graphics can't be drawn: \(Self.words(error))"
        }
    }

    private static func make(_ input: SceneRenderInput, request: RenderRequest, helper locate: () throws -> URL) async throws -> SceneFrames {
        let helper: URL, identity: SceneHelperIdentity
        do { helper = try locate(); identity = try SceneHelperIdentity.of(helper) }
        catch let error as SceneError {
            // A preview plays as without the scene and says why; an export fails here.
            guard request.forPreview else { throw VoxClipError.exportFailed(error.description) }
            return blocked(input, request: request, reason: error.description)
        }
        let assets = SceneAssets(root: input.folder.deletingLastPathComponent())
        var blocked = input.problem
        if blocked == nil {
            if !assets.isAllowed(input.asset) { blocked = Self.needsOK }
            else { do { _ = try assets.checkRemembered(input.asset) } catch let problem as SceneAssetProblem { blocked = problem.description } }
        }
        // A group's key knows nothing of where the group lies in the clip (look change 1).
        let keys = input.groups.map { group in
            SceneFrameKey(asset: input.asset, data: group.data, width: input.width, height: input.height, fps: input.fps,
                          frameCount: group.frames.count, layers: input.layers.map(Self.layer), helper: identity)
        }
        let registry = CacheKeyRegistry.shared(cache: input.cache), store = SceneFrameStore(cache: input.cache)
        // Each key is held before anything reads it: a key eviction is removing now is waited for, then found whole or gone.
        var frameLeases: [CacheKeyLease] = []
        for key in keys { frameLeases.append(await store.lease(key.value)) }
        var recordings: [Masked] = [], leases: [CacheKeyLease] = []
        // A scene that can't be shown needs no masks.
        if blocked == nil, input.layers.contains(where: { $0 != .front }) {
            let rate = request.timeline.sampleRate
            let sources: [(key: String?, url: URL, start: Double, end: Double)] = request.recordings.isEmpty
                ? [(request.sourceContentKey, request.sourceURL, 0, .infinity)]
                : request.recordings.map { ($0.key, $0.url, Double($0.region.offsetSamples) / rate, Double($0.region.endSample) / rate) }
            for source in sources {
                guard let contentKey = source.key, let folder = PersonMasks.cacheFolder(contentKey: contentKey, cache: input.cache, create: true) else {
                    throw VoxClipError.exportFailed("The person masks of this recording can't be kept in the cache.")
                }
                // Awaited like the drawn frames' keys: an entry eviction is removing is waited for (review 4b, 14).
                leases.append(await registry.lease(contentKey))
                let masks: PersonMasks
                do { masks = try await Self.masks(recording: source.url, contentKey: contentKey, folder: folder) }
                catch { throw VoxClipError.exportFailed("VoxClip could not read the recording for its person masks (\(error)).") }
                recordings.append(Masked(key: contentKey, start: source.start, end: source.end, masks: masks))
            }
        }
        return SceneFrames(input: input, store: store, keys: keys, forPreview: request.forPreview,
                           helper: helper, recordings: recordings, timeline: request.timeline, speed: request.speedTiming,
                           effects: request.effects, leases: (frameLeases, leases), blocked: blocked)
    }

    /// Recordings' person masks as opened last, newest last: a preview is built again after every edit, and opening reads
    /// the recording's list of pictures (10.3 ms for 3 s at load 22 to 191, growing with the recording).
    private static let opened = Mutex<[(key: String, masks: PersonMasks)]>([])
    static let keptMasks = 4

    /// The masks of a recording, opened once and kept for the next compositions (the newest `keptMasks`).
    static func masks(recording url: URL, contentKey: String, folder: URL) async throws -> PersonMasks {
        let key = [contentKey, url.standardizedFileURL.path, folder.standardizedFileURL.path].joined(separator: "\n")
        if let kept = opened.withLock({ list -> PersonMasks? in
            guard let i = list.firstIndex(where: { $0.key == key }) else { return nil }
            let entry = list.remove(at: i)
            list.append(entry)
            return entry.masks
        }) { return kept }
        let masks = try await PersonMasks.open(recording: url, contentKey: contentKey, folder: folder)
        opened.withLock { list in
            list.removeAll { $0.key == key }
            list.append((key, masks))
            if list.count > keptMasks { list.removeFirst(list.count - keptMasks) }
        }
        return masks
    }

    // MARK: Preparing

    /// Draws every missing frame and makes every missing person mask of the scene, reporting 0…1; with `still`, only
    /// what rendered frame `still` needs: that one frame, unless its chunk is drawn, kept in memory for the still and
    /// never written (look change 2), and its own mask. Each group is drawn by a session of its own, one after another,
    /// while the masks are made beside them. First checks this Mac's permission and the folder against its digest. Cancel
    /// the task to stop; what was made stays. Errors are plain words: a broken limit, a second helper crash, a missing or
    /// changed folder.
    @discardableResult
    public func prepare(still: Int? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> ScenePrepareStats {
        let started = Date()
        var stats = ScenePrepareStats()
        if let still, !input.shows(still) { progress?(1); return stats }
        let frames = still.map { [$0..<($0 + 1)] } ?? input.frames
        guard let helper else { throw VoxClipError.exportFailed(blocked ?? "The scene helper could not start.") }
        if let problem = input.problem { throw VoxClipError.exportFailed(problem) }
        if let broken = problem, blocked == nil { throw VoxClipError.exportFailed(broken) }
        let assets = SceneAssets(root: input.folder.deletingLastPathComponent())
        guard assets.isAllowed(input.asset) else { throw VoxClipError.exportFailed(Self.needsOK) }
        do { _ = try assets.check(input.asset) } catch let problem as SceneAssetProblem { throw VoxClipError.exportFailed(problem.description) }
        // The graphics and the masks are made at the same time: the page draws in the helper, the masks on other parts of
        // the Mac (about a third off the wait). One progress: how much of the longer of the two is left, each weighed by
        // what it took in the optimized build (graphics 71 ms a frame, masks 35 ms a picture, 2026-12-26). Stopping the
        // task stops both; the first failure stops the other and is the error.
        let weight = (graphics: 2.0, masks: needsMasks ? 1.0 : 0)
        let done = Mutex((graphics: 0.0, masks: needsMasks ? 0.0 : 1.0))
        let report: @Sendable (Double?, Double?) -> Void = { graphics, masks in
            let now = done.withLock { d in
                if let graphics { d.graphics = max(d.graphics, graphics) }
                if let masks { d.masks = max(d.masks, masks) }
                return d
            }
            progress?(1 - max((1 - now.graphics) * weight.graphics, (1 - now.masks) * weight.masks) / weight.graphics)
        }
        let jobs = self.jobs
        stats = try await withThrowingTaskGroup(of: ScenePrepareStats?.self) { group in
            group.addTask { try await self.drawGraphics(still: still, jobs: jobs, helper: helper) { report($0, nil) } }
            if needsMasks { group.addTask { try await self.prepareMasks(frames) { report(nil, $0) }; return nil } }
            var drawn = ScenePrepareStats()
            for try await result in group { if let result { drawn = result } }
            return drawn
        }
        progress?(1)
        stats.seconds = Date().timeIntervalSince(started)
        return stats
    }

    /// The graphics part of `prepare`, reporting 0…1: rendered frame `still` alone, or every missing chunk of each group.
    private func drawGraphics(still: Int?, jobs: [SceneDrawJob], helper: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> ScenePrepareStats {
        var stats = ScenePrepareStats()
        if let still, let g = input.group(of: still) {
            do { try await drawAlone(still, job: jobs[g], helper: helper, stats: &stats) }
            catch let error as SceneError { Self.noteBroken(jobs[g].key, error); throw VoxClipError.exportFailed(error.description) }
        } else {
            let queue = SceneDrawQueue(store: store, helper: { [helper] in helper })
            let views = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 4))
            let total = Double(jobs.reduce(0) { $0 + $1.key.frameCount })
            var done = 0.0
            for job in jobs {
                let share = Double(job.key.frameCount) / max(1, total), base = done
                do { try await queue.draw(job, views: views) { p in progress(base + p.fraction * share) } }
                catch let error as SceneError { Self.noteBroken(job.key, error); throw VoxClipError.exportFailed(error.description) }
                done += share
            }
            stats.framesDrawn = queue.drawnFrames.withLock { $0 }
            stats.groupsDrawn = queue.drawnJobs.withLock { $0 }
            stats.sessionOpenSeconds = queue.openSeconds.withLock { $0 }
        }
        progress(1)
        return stats
    }

    /// Each recording's pictures that rendered `frames` show, on its own timeline: the ones `person(at:)` looks up (a
    /// freeze's held picture, the first and last pictures held where the track is shorter).
    private func maskRanges(_ frames: [Range<Int>]) -> [(recording: Masked, ranges: [CMTimeRange])] {
        let ranges = shown(input.sourceRanges(of: frames, timeline: timeline, speed: speed))
        return recordings.map { recording in
            (recording, ranges.compactMap { range -> CMTimeRange? in
                let a = max(range.lowerBound, recording.start), b = min(range.upperBound, recording.end)
                guard b > a else { return nil }
                return recording.masks.held(CMTimeRange(start: CMTime(seconds: a - recording.start, preferredTimescale: 600_000),
                                                        end: CMTime(seconds: b - recording.start, preferredTimescale: 600_000)))
            })
        }
    }

    /// Source `ranges` as the pictures they show (`pictureTime`): a part a freeze holds becomes its held picture.
    private func shown(_ ranges: [Range<Double>]) -> [Range<Double>] {
        guard let freezes = effects?.freezes, !freezes.isEmpty else { return ranges }
        var result: [Range<Double>] = []
        for range in ranges {
            // Cut at every edge where the rule can change: a freeze's start or end, a recording's.
            let inside = (freezes.flatMap { [$0.start, $0.end] } + recordings.flatMap { [$0.start, $0.end] }).filter { range.contains($0) }
            let edges = Set([range.lowerBound, range.upperBound] + inside).sorted()
            for (a, b) in zip(edges, edges.dropFirst()) where b > a {
                let held = pictureTime(a)
                result.append(held == a ? a..<b : held..<(held + 0.001))
            }
        }
        return result
    }

    /// The source time of the picture shown at source time `sourceTime` (review 4b, 7): while a freeze holds, its first
    /// picture's (`ClipEffectsRenderInput.pictureTime`), inside the recording it started in, as the composition holds it.
    func pictureTime(_ sourceTime: Double) -> Double {
        guard let held = effects?.pictureTime(sourceTime), held != sourceTime,
              let recording = recordings.first(where: { $0.start <= held && held < $0.end }),
              recording.start <= sourceTime, sourceTime < recording.end else { return sourceTime }
        return held
    }

    /// Makes the person masks of the pictures rendered `frames` show, reporting 0…1. Cancel the task to stop; what was
    /// made stays.
    func prepareMasks(_ frames: [Range<Int>], progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let all = maskRanges(frames)
        for (i, entry) in all.enumerated() where !entry.ranges.isEmpty {
            let share = 1 / Double(all.count), base = share * Double(i)
            do { _ = try await entry.recording.masks.prepare(entry.ranges) { p in progress?(base + share * p.fraction) } }
            catch let error as CancellationError { throw error }
            catch { throw VoxClipError.exportFailed("The person masks could not be made (\(error)).") }
        }
    }

    /// Whether every person mask the pictures rendered `frames` show is made (true without `under` and `behind`). May
    /// read files: keep it off the main thread for long ranges.
    func masksMade(_ frames: [Range<Int>]) -> Bool {
        guard needsMasks else { return true }
        return maskRanges(frames).allSatisfy { $0.ranges.isEmpty || $0.recording.masks.summary(of: $0.ranges).isComplete }
    }

    /// Whether rendered frame `n` can be shown as drawn: outside the beats, or its chunk of every layer is in the cache,
    /// or it was drawn alone.
    func isDrawn(_ n: Int) -> Bool {
        guard let g = input.group(of: n), keys.indices.contains(g) else { return true }
        let chunk = (n - input.groups[g].frames.lowerBound) / SceneFrameStore.framesPerFile
        return keys[g].layers.allSatisfy { store.hasChunk(keys[g].value, $0, chunk: chunk) } || loose.withLock { $0.frames[n] != nil }
    }

    /// The share of the frames inside beats whose chunks are drawn, 0…1 (frames drawn alone don't count). Reads the
    /// cache folder: off the main thread.
    @concurrent func drawnShare() async -> Double {
        let total = input.groups.reduce(0) { $0 + $1.frames.count }
        guard total > 0, keys.count == input.groups.count else { return 1 }
        var drawn = 0
        for (job, group) in zip(jobs, input.groups) {
            for chunk in job.chunks where job.key.layers.allSatisfy({ store.hasChunk(job.key.value, $0, chunk: chunk) }) {
                drawn += min(SceneFrameStore.framesPerFile, group.frames.count - chunk * SceneFrameStore.framesPerFile)
            }
        }
        return Double(drawn) / Double(total)
    }

    /// The share of the pictures inside beats whose person masks are made, 0…1 (1 without `under` and `behind`). May
    /// read mask files: off the main thread.
    @concurrent func maskedShare() async -> Double {
        guard needsMasks else { return 1 }
        var requested = 0.0, missing = 0.0
        for entry in maskRanges(input.frames) where !entry.ranges.isEmpty {
            let summary = entry.recording.masks.summary(of: entry.ranges)
            requested += summary.requested; missing += summary.missing
        }
        return requested > 0 ? max(0, 1 - missing / requested) : 1
    }

    /// Draws rendered frame `n` (in `job`'s group) by itself for a still, through a session of its own, unless it is
    /// drawn already (`isDrawn`).
    private func drawAlone(_ n: Int, job: SceneDrawJob, helper: URL, stats: inout ScenePrepareStats) async throws {
        guard !isDrawn(n) else { return }
        let opening = Date()
        let session = try await SceneSession.open(job.spec, helper: helper)
        stats.sessionOpenSeconds.append(Date().timeIntervalSince(opening))
        do { try await drawAlone(n, with: session) } catch {
            await session.close()
            throw error
        }
        await session.close()
        stats.framesDrawn += 1
        stats.groupsDrawn = 1
    }

    /// Draws rendered frame `n` by itself through `session` (open for `n`'s group) and keeps it in memory, never in a
    /// chunk: the same bytes a chunk would hold (a still, preview's paused frame). Off the caller's actor.
    @concurrent func drawAlone(_ n: Int, with session: SceneSession) async throws {
        guard let g = input.group(of: n), keys.indices.contains(g) else { return }
        let key = keys[g]
        let buffers = try key.layers.map { _ in
            guard let buffer = SceneSession.makeBuffer(width: key.width, height: key.height) else { throw SceneError.invalidRequest("out of memory") }
            return buffer
        }
        _ = try await session.render(frame: n - input.groups[g].frames.lowerBound, layers: key.layers, into: buffers)
        var frames: [SceneLayer: SceneStoredFrame] = [:]
        for (layer, buffer) in zip(key.layers, buffers) { frames[layer] = try SceneFrameChunk.stored(buffer) }
        loose.withLock { kept in
            kept.frames[n] = frames
            kept.order.removeAll { $0 == n }
            kept.order.append(n)
            while kept.order.count > Self.looseFrames { kept.frames.removeValue(forKey: kept.order.removeFirst()) }
        }
    }

    // MARK: Reading (the compositor)

    /// The rendered frame a composition time shows, when it is inside a beat and the render has the scene's shape, and,
    /// in a preview, the scene can be shown (`problem`); nil otherwise, and the frame is then exactly as without a scene.
    /// An export never leaves its graphics out this way (review 4b, 5): it has every layer, or a layer it lacks fails it.
    func frame(at time: CMTime, size: CGSize) -> Int? {
        guard !forPreview || problem == nil else { return nil }
        return beatFrame(at: time, size: size)
    }

    /// The rendered frame a composition time shows when it is inside a beat and the render has the scene's shape, whether
    /// or not the scene can be shown.
    func beatFrame(at time: CMTime, size: CGSize) -> Int? {
        guard SceneRenderInput.shape(of: PixelSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))) == input.shape else {
            return nil
        }
        let n = RenderFrames.frame(at: time.seconds, fps: input.fps, count: input.frameCount)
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

    /// The compositor composed rendered frame `n` without a layer or a mask it shows.
    func noteLacking(_ n: Int) { _ = lacking.withLock { $0.insert(n) } }

    /// Whether frame `n` was composed lacking something that is there now; it is forgotten then. May read mask files:
    /// keep it off the main thread.
    func completedSinceComposed(_ n: Int) -> Bool {
        guard lacking.withLock({ $0.contains(n) }), isDrawn(n), masksMade([n..<(n + 1)]) else { return false }
        _ = lacking.withLock { $0.remove(n) }
        return true
    }

    /// `action` runs when a read finds a drawn chunk damaged (it is removed then): the preview's drawer draws it again
    /// (review 4b, 14). From any thread; nil stops it.
    func whenDamaged(_ action: (@Sendable () -> Void)?) { damaged.withLock { $0 = action } }

    /// One layer of frame `n` as a premultiplied picture over `output` (code values, no colour management), scaled from
    /// the size it was drawn at.
    func image(_ layer: SceneLayer, frame n: Int, output: CGSize) -> LayerImage {
        guard layers.contains(layer), let g = input.group(of: n), keys.indices.contains(g) else { return .none }
        let read = store.frame(keys[g], layer, n - input.groups[g].frames.lowerBound)
        if read == .damaged, let action = damaged.withLock({ $0 }) { action() }
        switch read.stored ?? loose.withLock({ $0.frames[n]?[layer] }) {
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

    /// The person in the camera picture shown at `sourceTime` (seconds on the project's source clock): the held picture's
    /// during a freeze, the first or last picture's where the track is shorter (review 4b, 7). An export that finds a
    /// mask not made (a damaged file, say) makes it again before it goes on; if that fails, the frame fails.
    func person(at sourceTime: Double) throws -> Person {
        let shown = pictureTime(sourceTime)
        guard let recording = recordings.first(where: { $0.start <= shown && shown < $0.end }) else { return .nobody }
        let time = recording.masks.held(CMTime(seconds: max(0, shown - recording.start), preferredTimescale: 600_000))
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
