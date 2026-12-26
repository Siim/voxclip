import Foundation
import CoreVideo
import Synchronization

/// One open scene, drawn by its own helper process. Ask for frames by number and layer, in any order; the pixels land in
/// pixel buffers you own: `kCVPixelFormatType_32BGRA`, premultiplied alpha, sRGB code values (see `SceneColor`).
///
/// Three kinds of error (doc/spec/scenes.md section 15):
/// - `invalidRequest` (wrong buffers, a frame outside the movie, layers not opened): nothing was drawn or written, the
///   session goes on.
/// - `CancellationError`: that call stopped; the session goes on. Its buffers may hold a partial copy: discard them.
/// - everything else is final: a page over a limit, a crash, or `close()` ends the helper (by its process number) and
///   every later call throws the same `SceneError`. Open a new session to start again. Discard the buffers of a call that
///   failed.
public final class SceneSession: Sendable {
    let core: SessionCore
    public let spec: SceneSpec
    public let limits: SceneLimits
    /// The helper's process number (for logs; VoxClip never needs to signal it itself).
    public var helperPID: Int32 { core.process.pid }
    /// Seconds from starting the helper until every view had run `ready` and `init(data)`.
    public let openSeconds: Double
    /// Whether the helper runs inside an App Sandbox (its signature carries the entitlement).
    public let isSandboxed: Bool
    /// The locks the helper reports as on.
    public let locks: [String]

    init(core: SessionCore, opened: Opened, openSeconds: Double) {
        self.core = core; spec = core.spec; limits = core.limits; self.openSeconds = openSeconds
        isSandboxed = opened.sandboxed; locks = opened.locks
    }

    deinit { core.terminate() }

    /// Starts a helper and opens the scene in `spec.views` views. Returns once every view is ready. Cancelling the
    /// calling task ends the helper this call started.
    /// - Parameter helper: the `voxclip-scene` executable inside the app bundle (`SceneHelper.locate()`, doc/spec/scenes.md section 11).
    public static func open(_ spec: SceneSpec, helper: URL, limits: SceneLimits = .standard) async throws -> SceneSession {
        try await open(spec, helper: helper, limits: limits, check: false, extraArguments: [])
    }

    /// Checks a spec without touching the disk.
    static func validate(_ spec: SceneSpec) throws {
        guard (16...4096).contains(spec.width), (16...4096).contains(spec.height) else { throw SceneError.invalidRequest("size \(spec.width)x\(spec.height) is outside 16...4096") }
        guard spec.frameCount >= 1, spec.frameCount <= 1_000_000 else { throw SceneError.invalidRequest("frame count \(spec.frameCount)") }
        guard spec.fps.isFinite, spec.fps >= 1, spec.fps <= 240 else { throw SceneError.invalidRequest("fps \(spec.fps)") }
        guard (1...4).contains(spec.views) else { throw SceneError.invalidRequest("views must be 1 to 4") }
        guard !spec.layers.isEmpty, Set(spec.layers).count == spec.layers.count else { throw SceneError.invalidRequest("layers must be a non-empty list without repeats") }
        if let d = spec.sceneJSON, d.count > SceneLimits.dataBytes { throw SceneError.invalidData("it is larger than 1 MB.") }
    }

    /// The scene's data as a JSON object: at most 1 MB, checked before it is parsed.
    static func data(_ spec: SceneSpec, folder: SceneFolder) throws -> String {
        guard let d = spec.sceneJSON ?? folder.sceneJSON else { throw SceneError.invalidData("there is no scene.json; a scene's texts, times, places and colours come from it.") }
        guard d.count <= SceneLimits.dataBytes else { throw SceneError.invalidData("it is larger than 1 MB.") }
        guard (try? JSONSerialization.jsonObject(with: d)) is [String: Any] else { throw SceneError.invalidData("it is not a JSON object.") }
        return String(decoding: d, as: UTF8.self)
    }

    /// A session's folder, read once: `scene.json` too when the spec gives no data, or names the folder's digest, which
    /// covers it.
    package static func readFolder(_ spec: SceneSpec, limits: SceneLimits) async throws -> SceneFolder {
        let url = spec.folder, readData = spec.sceneJSON == nil || spec.digest != nil
        return try await offExecutor { try SceneFolder.read(url, limits: limits, readData: readData) }
    }

    package static func open(_ spec: SceneSpec, helper: URL, limits: SceneLimits, check: Bool, extraArguments: [String],
                             extraSlots: Int = 0, folder given: SceneFolder? = nil, matchTries: Int = 3) async throws -> SceneSession {
        let lim = limits.clamped
        try validate(spec)
        try Task.checkCancellation()
        let folder: SceneFolder
        if let given { folder = given } else { folder = try await readFolder(spec, limits: lim) }
        // What was checked is what is drawn (review 4b, 1): the bytes read once here, the ones the helper gets, have the
        // digest this drawing may use, or nothing starts.
        if let expected = spec.digest, folder.digest != expected { throw SceneError.invalidFolder("it changed since VoxClip checked it.") }
        let json = try data(spec, folder: folder)
        try Task.checkCancellation()

        let slotBytes = spec.width * spec.height * 4
        let slotCount = spec.views * spec.layers.count * 2 + extraSlots
        try await OpenGate.shared.acquire()
        var gateHeld = true
        func releaseGate() async { if gateHeld { gateHeld = false; await OpenGate.shared.release() } }
        let core: SessionCore
        let t0 = ProcStats.now()
        do {
            try Task.checkCancellation()
            let assets = try SharedRegion.create(size: folder.packSize)
            folder.writePack(into: assets.base, capacity: assets.size)
            let frames = try SharedRegion.create(size: slotBytes * slotCount)
            let before = Set(ProcStats.webKitProcesses().keys), wallStart = ProcStats.wallNow()
            let process: HelperProcess
            do { process = try HelperProcess.spawn(executable: helper, arguments: extraArguments, frames: frames, assets: assets) }
            catch { assets.release(); frames.release(); throw error }
            // The helper holds its own descriptors now. The asset pack is never read by us again.
            assets.release()
            frames.closeDescriptor()
            core = SessionCore(spec: spec, limits: lim, process: process, frames: frames, slotBytes: slotBytes, slotCount: slotCount,
                               openWindow: (before, wallStart))
            core.start()
        } catch { await releaseGate(); throw error }

        let host = "s" + (0..<6).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let req = OpenRequest(width: spec.width, height: spec.height, fps: spec.fps, frameCount: spec.frameCount, views: spec.views,
                              slotBytes: slotBytes, slotCount: slotCount, sceneJSON: json, host: host, check: check,
                              readyMs: Int(seconds(lim.readyBackstop) * 1000), seekMs: Int(seconds(lim.seekBackstop) * 1000),
                              snapshotMs: Int(seconds(lim.snapshotBackstop) * 1000))
        // Backstop for a helper that never answers (its own ready timer normally fires first).
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds(lim.readyBackstop) + 5) { [weak core] in
            guard let core, core.state.withLock({ $0.openedInfo == nil }) else { return }
            core.fail(.stalled(phase: "ready", frame: nil, seconds: seconds(lim.readyBackstop)))
        }
        let cancelled = Once()
        do {
            return try await withTaskCancellationHandler {
                core.process.send(.open(req))
                try await core.waitLoaded()
                core.closeOpenWindow()
                await releaseGate()
                let opened = try await core.waitOpened()
                let match = try await matchViews(core: core, views: Array(0..<spec.views), candidates: core.candidates, tries: matchTries)
                core.adopt(views: match.views, uncertain: match.uncertain, candidates: core.candidates)
                try Task.checkCancellation()
                return SceneSession(core: core, opened: opened, openSeconds: ProcStats.now() - t0)
            } onCancel: {
                if cancelled.fire() { core.terminate() }
            }
        } catch {
            await releaseGate()
            core.fail(error as? SceneError ?? .helperCrashed("\(error)"))
            _ = await core.waitForExit(seconds: 5)
            if Task.isCancelled { throw CancellationError() }
            throw core.failure ?? (error as? SceneError ?? .closed)
        }
    }

    /// Finds each view's web process (see `match`). A view it can't be sure about is not given up: every candidate that
    /// can't be excluded (all fresh WebContent processes not matched to another view) is kept as uncertain, and their
    /// growth since the open counts toward the scene's memory. Its processor limits fall back to the clock.
    static func matchViews(core: SessionCore, views: [Int], candidates: [ProcStats.Identity: String], tries: Int = 3) async throws -> ViewMatch {
        let probe = MatchProbe(
            cpu: { $0.alive ? ProcStats.cpuSeconds($0.pid) : nil },
            burn: { view in
                let id = core.nextID()
                do { _ = try await core.request(id, slots: [], .burn(BurnRequest(id: id, view: view, ms: 150))); return true }
                catch SceneError.invalidRequest { return false }   // the burn did not run
            },
            rest: { try await Task.sleep(for: .milliseconds(Int($0 * 1000))) },
            now: { ProcStats.now() })
        let web = candidates.filter { $0.value.contains("WebContent") }.map(\.key)
        var out = ViewMatch(views: core.state.withLock { $0.viewProc })
        for view in views {
            out.views[view] = nil
            let others = Set(out.views.filter { $0.key != view }.values)
            let pool = web.filter { !others.contains($0) }
            guard !pool.isEmpty else { continue }
            let (pick, notes) = try await match(view: view, among: pool, probe: probe, tries: tries)
            core.state.withLock { s in for n in notes where s.matchNotes.count < 40 { s.matchNotes.append(n) } }
            if let pick { out.views[view] = pick } else { out.uncertain.formUnion(pool) }
        }
        out.uncertain.subtract(out.views.values)
        return out
    }

    /// The one candidate whose processor time follows the view's burns. Each try compares every candidate's time during
    /// a burn with its own during an equally long quiet moment just before, so a neighbour that is busy anyway scores
    /// about zero. A try counts when the best score is clear (30 ms or more, the next under a quarter of it); a burn that
    /// didn't run counts for nothing. Two counting tries that agree make the match; nil if `tries` tries don't.
    package static func match(view: Int, among pool: [ProcStats.Identity], probe: MatchProbe, tries: Int) async throws -> (ProcStats.Identity?, [String]) {
        var picks: [ProcStats.Identity] = [], notes: [String] = []
        for _ in 0..<max(0, tries) {
            var score: [ProcStats.Identity: Double] = [:]
            var ran = true
            // Under heavy load 150 ms of clock may be little processor time: burn again until it is clear (4 at most).
            for _ in 0..<4 {
                let q0 = pool.map { probe.cpu($0) }, tq0 = probe.now()
                try await probe.rest(0.15)
                let q1 = pool.map { probe.cpu($0) }, tq = probe.now() - tq0
                let b0 = pool.map { probe.cpu($0) }, tb0 = probe.now()
                guard try await probe.burn(view) else { ran = false; break }
                let b1 = pool.map { probe.cpu($0) }, tb = probe.now() - tb0
                for (i, c) in pool.enumerated() {
                    guard let qa = q0[i], let qb = q1[i], let ba = b0[i], let bb = b1[i] else { continue }
                    score[c, default: 0] += (bb - ba) - (qb - qa) * (tq > 0 ? tb / tq : 1)
                }
                if (score.values.max() ?? 0) >= 0.06 { break }
            }
            let ranked = score.sorted { $0.value > $1.value }
            notes.append("view \(view): " + (ran ? ranked.prefix(3).map { "\($0.key.pid) \(SceneChecker.num($0.value * 1000)) ms" }.joined(separator: ", ") : "the burn did not run")
                         + " of \(pool.count) candidates")
            guard ran, let best = ranked.first, best.value >= 0.03, (ranked.dropFirst().first?.value ?? 0) < best.value / 4 else { continue }
            if let last = picks.last, last != best.key { picks = [] }
            picks.append(best.key)
            if picks.count == 2 { return (best.key, notes) }
        }
        return (nil, notes)
    }

    /// Each view's web process, as matched (nil where it could not be).
    package var viewProcesses: [Int: Int32] { core.state.withLock { $0.viewProc.mapValues(\.pid) } }

    // MARK: frames

    /// Draws one frame and copies each layer into its buffer (same order as `layers`).
    @discardableResult
    public func render(frame: Int, layers: [SceneLayer], into buffers: [CVPixelBuffer]) async throws -> SceneFrameTiming {
        try checkLayers(layers, buffers)
        return try await render(frame: frame, capture: .layers(layers), view: nil, preview: false) { ptrs in
            for (p, b) in zip(ptrs, buffers) { try PixelOps.copy(slot: p, width: spec.width, height: spec.height, into: b) }
        }.1
    }

    @discardableResult
    public func render(frame: Int, layer: SceneLayer, into buffer: CVPixelBuffer) async throws -> SceneFrameTiming {
        try await render(frame: frame, layers: [layer], into: [buffer])
    }

    /// For scrubbing: the newest call wins. An older preview, running or waiting, throws `CancellationError`, and once a
    /// newer one has copied its pixels no older one writes into its buffers.
    @discardableResult
    public func preview(frame: Int, layers: [SceneLayer], into buffers: [CVPixelBuffer]) async throws -> SceneFrameTiming {
        try checkLayers(layers, buffers)
        return try await render(frame: frame, capture: .layers(layers), view: nil, preview: true) { ptrs in
            for (p, b) in zip(ptrs, buffers) { try PixelOps.copy(slot: p, width: spec.width, height: spec.height, into: b) }
        }.1
    }

    /// Every check that needs no helper, before any slot is taken or byte written.
    func checkLayers(_ layers: [SceneLayer], _ buffers: [CVPixelBuffer]) throws {
        try checkLayerList(layers)
        guard buffers.count == layers.count else { throw SceneError.invalidRequest("one buffer per layer") }
        try PixelOps.preflight(buffers, width: spec.width, height: spec.height)
    }

    /// The layer list alone: before any buffer is made for it.
    func checkLayerList(_ layers: [SceneLayer]) throws {
        guard !layers.isEmpty, Set(layers).count == layers.count else { throw SceneError.invalidRequest("layers must be a non-empty list without repeats") }
        guard Set(layers).isSubset(of: Set(spec.layers)) else {
            throw SceneError.invalidRequest("layers \(layers.map(\.rawValue)) were not opened (opened: \(spec.layers.map(\.rawValue)))")
        }
    }

    /// One frame, any capture; `body` reads the slots before they are reused.
    package func render<T>(frame: Int, capture: Capture, view: Int?, preview: Bool, export: Bool = false,
                           _ body: ([UnsafeRawPointer]) throws -> T) async throws -> (T, SceneFrameTiming) {
        guard frame >= 0, frame < spec.frameCount else { throw SceneError.invalidRequest("frame \(frame) is outside 0..<\(spec.frameCount)") }
        guard capture.isWellFormed else { throw SceneError.invalidRequest("bad capture") }
        if case .layers(let l) = capture, !Set(l).isSubset(of: Set(spec.layers)) {
            throw SceneError.invalidRequest("layers \(l.map(\.rawValue)) were not opened (opened: \(spec.layers.map(\.rawValue)))")
        }
        if let v = view, v < 0 || v >= spec.views { throw SceneError.invalidRequest("no view \(v)") }
        if let f = core.failure { throw f }
        let token = CancelToken()
        if Task.isCancelled { throw CancellationError() }   // a cancelled preview takes no number: it must not replace the newest
        let gen = preview ? core.beginPreview(token) : 0
        if token.isCancelled || Task.isCancelled { throw CancellationError() }
        let slots = try await core.acquireSlots(capture.slotCount, token: token)
        let id = core.nextID()
        if preview, !core.isCurrentPreview(gen, id: id) { core.releaseSlots(slots); throw CancellationError() }
        let reply = try await core.request(id, slots: slots, pictures: capture.pictures, token: token,
                                           .frame(FrameRequest(id: id, frame: frame, capture: capture, slots: slots, view: view, export: export)))
        guard case .frameDone(let d) = reply else { core.releaseSlots(slots); throw SceneError.helperCrashed("unexpected reply") }
        let timing = SceneFrameTiming(seekMs: d.seekMs, snapshotMs: d.snapshotMs, matteMs: d.matteMs, view: d.view, parts: d.parts ?? [:])
        guard preview else { return (try core.withSlots(slots, body), timing) }
        // Previews publish one at a time and only while they are the newest.
        return (try core.publishPreview(gen, slots, body), timing)
    }

    /// Frames in order for export. Pull-driven: at most `ahead` frames (default two per view, never more than 8) are
    /// drawn ahead of the consumer, so a paused encoder holds at most that many frames of pixels. Stopping the loop,
    /// cancelling its task or dropping the iterator cancels the frames still being drawn.
    public func exportFrames(_ range: Range<Int>, layers: [SceneLayer], ahead: Int? = nil,
                             makeBuffer: @escaping @Sendable (Int, SceneLayer) throws -> CVPixelBuffer) -> SceneExport {
        exportFrames(range, layers: layers, ahead: ahead, makeBuffer: makeBuffer, beforeCopy: nil)
    }

    /// Tests: `beforeCopy` runs right before a frame is copied into its buffers (to hold a copy under way).
    package func exportFrames(_ range: Range<Int>, layers: [SceneLayer], ahead: Int? = nil,
                              makeBuffer: @escaping @Sendable (Int, SceneLayer) throws -> CVPixelBuffer,
                              beforeCopy: (@Sendable (Int) -> Void)?) -> SceneExport {
        SceneExport(session: self, range: range, layers: layers, ahead: max(1, min(8, ahead ?? spec.views * 2)), makeBuffer: makeBuffer,
                    beforeCopy: beforeCopy)
    }

    /// Ends the helper (a polite quit, then SIGKILL by process number after 2 s) and frees the shared memory. From the
    /// moment it is called no new frame starts; it returns only after every copy into a caller's buffer has finished.
    public func close() async { await core.close(grace: 2) }

    /// Process numbers of the processes counted for this scene's memory (the helper and its web processes).
    public var watchedProcesses: [Int32] { core.state.withLock { $0.members.keys.map(\.pid) }.sorted() }
    /// What each counted process is ("helper", "view 0", "GPU", ...).
    package var members: [Int32: String] { core.state.withLock { Dictionary($0.members.map { ($0.key.pid, $0.value) }, uniquingKeysWith: { a, _ in a }) } }
    /// Highest footprint seen in any one counted WebKit process, and of the scene as a whole, in bytes.
    public var peakPageMemory: UInt64 { core.state.withLock { $0.peakProcess } }
    public var peakSceneMemory: UInt64 { core.state.withLock { $0.peakScene } }
    /// The error that ended the session, if any.
    public var failure: SceneError? { core.failure }

    package func probe(view: Int, frame: Int) async throws -> String {
        let id = core.nextID()
        let r = try await core.request(id, slots: [], .probe(ProbeRequest(id: id, view: view, frame: frame)))
        guard case .probeResult(let p) = r else { throw SceneError.helperCrashed("unexpected reply") }
        return p.json
    }

    /// Reloads one view with other data (the checker's "change a value" pass). Serialised like `open`; processes that
    /// appear meanwhile are counted until the view is matched again.
    package func reload(view: Int, sceneJSON: String) async throws {
        try await OpenGate.shared.acquire()
        let keep = core.state.withLock { s in s.members.filter { !$0.value.hasPrefix("candidate ") && !$0.value.hasPrefix("view ") } }
        let old = core.state.withLock { $0.viewProc[view] }
        core.reopenWindow(before: Set(ProcStats.webKitProcesses().keys), wallStart: ProcStats.wallNow())
        let id = core.nextID()
        do {
            _ = try await core.request(id, slots: [], .reload(ReloadRequest(id: id, view: view, sceneJSON: sceneJSON)))
            core.closeOpenWindow()
            await OpenGate.shared.release()
        } catch { core.closeOpenWindow(); await OpenGate.shared.release(); throw error }
        var candidates = core.candidates
        if let old { candidates[old] = "candidate com.apple.WebKit.WebContent" }
        for (v, p) in core.state.withLock({ $0.viewProc }) where v != view { candidates[p] = "candidate com.apple.WebKit.WebContent" }
        let match = try await Self.matchViews(core: core, views: [view], candidates: candidates)
        core.adopt(views: match.views, uncertain: match.uncertain, candidates: core.candidates, keep: keep)
    }
    package func sendTestCrash() { core.process.send(.testCrash) }
}

/// One exported frame: a buffer per layer, in the order asked for.
public struct SceneFrame: @unchecked Sendable {
    public let index: Int
    public let layers: [SceneLayer]
    public let buffers: [CVPixelBuffer]
    public let timing: SceneFrameTiming
}

/// Frames of an export, in order, drawn at most `ahead` frames ahead of the consumer.
public struct SceneExport: AsyncSequence, Sendable {
    public typealias Element = SceneFrame
    let session: SceneSession
    let range: Range<Int>
    let layers: [SceneLayer]
    let ahead: Int
    let makeBuffer: @Sendable (Int, SceneLayer) throws -> CVPixelBuffer
    let beforeCopy: (@Sendable (Int) -> Void)?

    public func makeAsyncIterator() -> Iterator { Iterator(self) }

    public final class Iterator: AsyncIteratorProtocol {
        let export: SceneExport
        private var started: Int
        private var emit: Int
        private var done = false
        private var listChecked = false
        private let tasks = TaskBox()
        /// The buffers of frames started and not yet handed out: none of them may be given again until then.
        private var onTheirWay: [Int: [CVPixelBuffer]] = [:]

        init(_ e: SceneExport) { export = e; started = e.range.lowerBound; emit = e.range.lowerBound }
        deinit { tasks.cancelAll() }

        public func next() async throws -> SceneFrame? {
            guard !done, emit < export.range.upperBound else { return nil }
            let e = export, w = e.session.spec.width, h = e.session.spec.height
            do {
                if !listChecked { try e.session.checkLayerList(e.layers); listChecked = true }   // before the first buffer
                try Task.checkCancellation()   // a cancelled export starts no new frame
                // Top up the window only when the consumer takes a frame.
                while started < e.range.upperBound && started - emit < e.ahead {
                    let n = started
                    let buffers = try e.layers.map { try e.makeBuffer(n, $0) }
                    // The same checks as render and preview, on the whole array, before the frame starts.
                    try PixelOps.preflight(buffers, width: w, height: h)
                    if let i = buffers.firstIndex(where: { b in onTheirWay.values.contains { $0.contains { $0 === b } } }) {
                        throw SceneError.invalidRequest("pixel buffer \(i + 1) for frame \(n) still belongs to a frame on its way; each frame needs its own buffers until it is handed out")
                    }
                    onTheirWay[n] = buffers
                    let frame = SceneFrame.Box(buffers)
                    tasks.put(n, Task {
                        let t = try await e.session.render(frame: n, capture: .layers(e.layers), view: nil, preview: false, export: true) { ptrs in
                            e.beforeCopy?(n)
                            for (p, b) in zip(ptrs, frame.buffers) { try PixelOps.copy(slot: p, width: w, height: h, into: b) }
                        }.1
                        return SceneFrame(index: n, layers: e.layers, buffers: frame.buffers, timing: t)
                    })
                    started += 1
                }
            } catch { await finish(); throw error }
            guard let task = tasks.take(emit) else { await finish(); return nil }
            let n = emit
            emit += 1
            let box = tasks
            do {
                let f = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel(); box.cancelAll() }
                onTheirWay[n] = nil
                return f
            } catch { onTheirWay[n] = nil; await finish(); throw error }
        }

        /// Cancels the frames on their way and waits for them, so that once `next()` has thrown no frame can still write
        /// into a buffer.
        private func finish() async { done = true; await tasks.cancelAndWait(); onTheirWay = [:] }
    }

    final class TaskBox: Sendable {
        private let tasks = Mutex<[Int: Task<SceneFrame, Error>]>([:])
        func put(_ n: Int, _ t: Task<SceneFrame, Error>) { tasks.withLock { $0[n] = t } }
        func take(_ n: Int) -> Task<SceneFrame, Error>? { tasks.withLock { $0.removeValue(forKey: n) } }
        /// Cancels every frame on its way; they stay here until someone waits for them.
        func cancelAll() { tasks.withLock { t in t.values.forEach { $0.cancel() } } }
        func cancelAndWait() async {
            let all = tasks.withLock { t -> [Task<SceneFrame, Error>] in let a = Array(t.values); t = [:]; return a }
            for t in all { t.cancel() }
            for t in all { _ = await t.result }
        }
    }
}

extension SceneFrame {
    /// Buffers handed to a drawing task (CVPixelBuffer is thread-safe to pass; the task alone writes them).
    final class Box: @unchecked Sendable { let buffers: [CVPixelBuffer]; init(_ b: [CVPixelBuffer]) { buffers = b } }
}

extension SceneSession {
    /// A pixel buffer in the layout the session writes: 32BGRA, IOSurface-backed, the scene's size.
    public static func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                                    kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        return pb
    }
}

/// What the view match found: each view's process, and for a view it couldn't be sure about, every candidate that
/// couldn't be excluded.
package struct ViewMatch: Sendable {
    package var views: [Int: ProcStats.Identity] = [:]
    package var uncertain: Set<ProcStats.Identity> = []
}

/// How the view match measures, so a test can give it a made-up Mac.
package struct MatchProbe: Sendable {
    package var cpu: @Sendable (ProcStats.Identity) -> Double?
    /// Burns in the view's page; false if the burn did not run.
    package var burn: @Sendable (Int) async throws -> Bool
    package var rest: @Sendable (Double) async throws -> Void
    package var now: @Sendable () -> Double
    package init(cpu: @escaping @Sendable (ProcStats.Identity) -> Double?, burn: @escaping @Sendable (Int) async throws -> Bool,
                 rest: @escaping @Sendable (Double) async throws -> Void, now: @escaping @Sendable () -> Double) {
        self.cpu = cpu; self.burn = burn; self.rest = rest; self.now = now
    }
}
