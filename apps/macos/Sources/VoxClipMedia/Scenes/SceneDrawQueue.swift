import CoreVideo
import Foundation
import Synchronization
import VoxClipCore
import VoxClipSceneClient

/// What a drawing needs: the scene's frames for one size, all inside its beats (every other frame is empty by contract).
public struct SceneDrawJob: Sendable, Equatable {
    public let key: SceneFrameKey
    public let folder: URL
    /// Frames that show a beat (`SceneTiming.frames`), merged and in order.
    public let frames: [Range<Int>]

    public init(key: SceneFrameKey, folder: URL, frames: [Range<Int>]) { self.key = key; self.folder = folder; self.frames = frames }

    public var spec: SceneSpec {
        SceneSpec(folder: folder, width: key.width, height: key.height, fps: key.fps, frameCount: key.frameCount,
                  sceneJSON: key.data, layers: key.layers, views: 1, digest: key.asset)
    }

    /// The chunks (30 frames each) that hold at least one frame inside a beat, in order.
    public var chunks: [Int] {
        var result: [Int] = []
        for range in frames where !range.isEmpty && range.lowerBound >= 0 {
            for chunk in (range.lowerBound / SceneFrameStore.framesPerFile)...((range.upperBound - 1) / SceneFrameStore.framesPerFile)
            where result.last != chunk { result.append(chunk) }
        }
        return result
    }

    /// The frames of `chunk` inside a beat, as ranges.
    func frames(in chunk: Int) -> [Range<Int>] {
        let lower = chunk * SceneFrameStore.framesPerFile, upper = min(key.frameCount, lower + SceneFrameStore.framesPerFile)
        return frames.compactMap { range in
            let from = max(range.lowerBound, lower), to = min(range.upperBound, upper)
            return from < to ? from..<to : nil
        }
    }
}

/// How far a scene's drawing is, as the screens show it ("drawing graphics, 40 %").
public enum SceneDrawProgress: Sendable, Equatable {
    case drawing(done: Int, of: Int)
    case ready
    public var fraction: Double { if case .drawing(let done, let total) = self { total > 0 ? Double(done) / Double(total) : 1 } else { 1 } }
}

/// Draws scenes into the cache (scene plan 4b, decision 1): only the frames inside beats, one chunk of 30 frames and
/// layer at a time, written whole. A page that breaks a limit stops the drawing with the reason in plain words; a crashed
/// helper is started once more, then it is an error. Draws nothing that is already in the cache.
public actor SceneDrawQueue {
    public let store: SceneFrameStore
    private let helper: @Sendable () throws -> URL
    private let limits: SceneLimits
    /// Tests: the helper each new session starts, by process number, so a test can end the one it started.
    nonisolated let started = Mutex<[Int32]>([])
    #if DEBUG
    /// Tests: every helper any queue of this process started, by process number and the store it drew into, for queues a
    /// test can't reach (an export's own). A test counts and ends only the ones that drew into its own cache, so helpers
    /// of suites running beside it never count.
    static let everyStarted = Mutex<[(pid: Int32, store: URL)]>([])

    /// Tests: the helpers that drew into the cache at `cache`, by process number, in the order they started.
    static func started(drawingInto cache: URL) -> [Int32] {
        let own = cache.appendingPathComponent(SceneFrameStore.folderName, isDirectory: true).standardizedFileURL.path
        return everyStarted.withLock { $0.filter { $0.store.standardizedFileURL.path == own }.map(\.pid) }
    }
    #endif
    /// Frames drawn and jobs that drew any, over this queue's life; seconds each session took to open.
    public nonisolated let drawnFrames = Mutex(0)
    public nonisolated let drawnJobs = Mutex(0)
    public nonisolated let openSeconds = Mutex<[Double]>([])

    public init(store: SceneFrameStore, helper: @escaping @Sendable () throws -> URL = { try SceneHelper.locate() },
                limits: SceneLimits = .standard) {
        self.store = store; self.helper = helper; self.limits = limits
    }

    /// The chunks of `job` not drawn yet, `around` a frame first (preview: the playhead), then onwards, then before it.
    public nonisolated func missing(_ job: SceneDrawJob, around frame: Int? = nil) -> [Int] { Self.missing(job, store: store, around: frame) }

    /// `missing(_:around:)` in `store`.
    static func missing(_ job: SceneDrawJob, store: SceneFrameStore, around frame: Int? = nil) -> [Int] {
        let missing = job.chunks.filter { chunk in job.key.layers.contains { !store.hasChunk(job.key.value, $0, chunk: chunk) } }
        guard let frame else { return missing }
        let here = max(0, frame) / SceneFrameStore.framesPerFile
        return missing.filter { $0 >= here } + missing.filter { $0 < here }.reversed()
    }

    /// Draws every missing chunk of `job` with `views` web views, in the order of `missing(job, around:)`, reporting
    /// progress after each chunk. A chunk is always drawn whole. Cancelling stops between frames; chunks written stay.
    public func draw(_ job: SceneDrawJob, around frame: Int? = nil, views: Int = 2,
                     progress: (@Sendable (SceneDrawProgress) -> Void)? = nil) async throws {
        let todo = missing(job, around: frame)
        let total = job.chunks.count
        var done = total - todo.count
        progress?(todo.isEmpty ? .ready : .drawing(done: done, of: total))
        guard !todo.isEmpty else { return }
        drawnJobs.withLock { $0 += 1 }
        let lease = await store.lease(job.key.value)
        defer { lease.release() }
        var spec = job.spec
        spec.views = max(1, min(4, views))
        var session: SceneSession?
        var restarted = false
        var queue = todo[...]
        do {
            while let chunk = queue.first {
                try Task.checkCancellation()
                do {
                    if session == nil {
                        let opening = Date()
                        let opened = try await SceneSession.open(spec, helper: try helper(), limits: limits)
                        openSeconds.withLock { $0.append(Date().timeIntervalSince(opening)) }
                        started.withLock { $0.append(opened.helperPID) }
                        #if DEBUG
                        Self.everyStarted.withLock { $0.append((opened.helperPID, store.root)) }
                        #endif
                        session = opened
                    }
                    try await Self.drawChunk(chunk, of: job, with: session!, store: store) { [self] in drawnFrames.withLock { $0 += 1 } }
                    queue.removeFirst()
                    done += 1
                    progress?(queue.isEmpty ? .ready : .drawing(done: done, of: total))
                } catch let error as SceneError {
                    if let session { await session.close() }
                    session = nil
                    guard case .helperCrashed = error, !restarted else { throw error }
                    // A crashed helper is started once more; a second crash is an error.
                    restarted = true
                }
            }
        } catch {
            if let session { await session.close() }
            throw error
        }
        if let session { await session.close() }
    }

    /// Draws `chunk` of `job` through `session` (opened for the job's key) and writes it whole, off the caller's actor:
    /// the queue's and the preview's drawing (`ScenePreviewDrawer`). Cancelling stops between frames and writes nothing.
    @concurrent static func drawChunk(_ chunk: Int, of job: SceneDrawJob, with session: SceneSession, store: SceneFrameStore,
                                      counted: (@Sendable () -> Void)? = nil) async throws {
        let key = job.key, first = chunk * SceneFrameStore.framesPerFile
        let count = min(SceneFrameStore.framesPerFile, key.frameCount - first)
        var encoded = Dictionary(uniqueKeysWithValues: key.layers.map { ($0, [SceneFrameChunk.Encoded](repeating: .empty, count: count)) })
        for range in job.frames(in: chunk) {
            for try await frame in session.exportFrames(range, layers: key.layers, makeBuffer: { _, _ in
                guard let buffer = SceneSession.makeBuffer(width: key.width, height: key.height) else { throw SceneError.invalidRequest("out of memory") }
                return buffer
            }) {
                for (layer, buffer) in zip(frame.layers, frame.buffers) { encoded[layer]![frame.index - first] = try store.encode(buffer) }
                counted?()
                try Task.checkCancellation()
            }
        }
        for layer in key.layers where !store.hasChunk(key.value, layer, chunk: chunk) {
            try store.write(key, layer, chunk: chunk, encoded: encoded[layer]!)
        }
    }
}
