import AppKit
import WebKit
import Security
import Synchronization
import VoxClipSceneClient

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// The only way out of the helper. Thread-safe; after a fatal report nothing else is sent, and the helper ends itself
/// shortly after in case the client has not already ended it.
enum Reply {
    private static let dead = Mutex(false)

    static func send(_ m: HelperMessage) {
        guard let bytes = try? WireIO.encode(m) else { return }
        dead.withLock { d in
            guard !d else { return }
            if !WireIO.writeAll(HelperFD.replies, bytes) { _exit(0) }  // the client is gone
        }
    }

    static func fatal(_ f: Failure) {
        let first = dead.withLock { d -> Bool in
            guard !d else { return false }
            if let bytes = try? WireIO.encode(HelperMessage.failed(f)) { _ = WireIO.writeAll(HelperFD.replies, bytes) }
            d = true
            return true
        }
        if first { DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { _exit(70) } }
    }
}

/// A limit timer on a background queue: it fires even if the main thread is stuck.
final class Deadline: Sendable {
    private let armed = Mutex(true)
    init(ms: Int, _ failure: Failure) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(ms)) { [self] in
            if armed.withLock({ a in let was = a; a = false; return was }) { Reply.fatal(failure) }
        }
    }
    func disarm() { armed.withLock { $0 = false } }
}

/// Bytes of a snapshot as premultiplied BGRA; converts only if WebKit ever hands back another layout.
struct Bitmap: @unchecked Sendable {
    let data: CFData
    let rowBytes: Int
    var pointer: UnsafeRawPointer { UnsafeRawPointer(CFDataGetBytePtr(data)!) }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let premulBGRA = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    init(_ img: CGImage) {
        let srgb = img.colorSpace?.name == CGColorSpace.sRGB
        if srgb, img.bitsPerPixel == 32, img.bitsPerComponent == 8, img.bitmapInfo.rawValue & 0x701F == Self.premulBGRA,
           let d = img.dataProvider?.data {
            data = d; rowBytes = img.bytesPerRow; return
        }
        let w = img.width, h = img.height
        let m = CFDataCreateMutable(nil, w * h * 4)!
        CFDataSetLength(m, w * h * 4)
        let ctx = CGContext(data: CFDataGetMutableBytePtr(m), width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: Self.sRGB, bitmapInfo: Self.premulBGRA)!
        ctx.setBlendMode(.copy)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        data = m; rowBytes = w * 4
    }
}

@MainActor final class Helper {
    enum Job {
        case frame(FrameRequest), probe(ProbeRequest), reload(ReloadRequest), burn(BurnRequest)
        var id: UInt64 { switch self { case .frame(let f): f.id; case .probe(let p): p.id; case .reload(let r): r.id; case .burn(let b): b.id } }
        var view: Int? { switch self { case .frame(let f): f.view; case .probe(let p): p.view; case .reload(let r): r.view; case .burn(let b): b.view } }
        var export: Bool { if case .frame(let f) = self { return f.export }; return false }
    }

    let locks: Locks
    let frames: SharedRegion
    let pack: AssetPackReader
    var request: OpenRequest?
    var json: Any = NSNull()
    var views: [SceneView] = []
    var jobs: [Job] = []
    var running: [UInt64: Bool] = [:]   // id -> part of an export
    var cancelled: Set<UInt64> = []
    var opened = false
    var opening = false
    private var activity: (any NSObjectProtocol)?
    private var activityLevel = 0
    private var activityGeneration = 0
    let matte = DispatchQueue(label: "voxclip.scene.matte", qos: .userInitiated, attributes: .concurrent)

    init(locks: Locks, frames: SharedRegion, pack: AssetPackReader) {
        self.locks = locks; self.frames = frames; self.pack = pack
        // A helper that is never given a scene ends by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            MainActor.assumeIsolated { if self?.request == nil { exit(0) } }
        }
    }

    static var sandboxed: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return (SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool) == true
    }

    func handle(_ m: ClientMessage) {
        switch m {
        case .open(let r): Task { await open(r) }
        case .frame(let f): enqueue(.frame(f))
        case .probe(let p): enqueue(.probe(p))
        case .reload(let r): enqueue(.reload(r))
        case .burn(let b): enqueue(.burn(b))
        case .cancel(let id):
            if let i = jobs.firstIndex(where: { $0.id == id }) { jobs.remove(at: i); Reply.send(.cancelled(id)) }
            else if running[id] != nil { cancelled.insert(id) }
        case .quit:
            views.forEach { $0.close() }
            exit(0)
        case .testCrash:
            #if DEBUG
            abort()
            #else
            break
            #endif
        }
    }

    private func enqueue(_ j: Job) {
        if let v = j.view, request == nil || v < 0 || v >= request!.views {
            Reply.send(.failed(Failure(id: j.id, kind: .badRequest, message: "no view \(v)"))); return
        }
        jobs.append(j)
        pump()
    }

    private func pump() {
        defer { updateActivity() }
        guard opened else { return }
        for v in views where !v.busy {
            guard let i = jobs.firstIndex(where: { $0.view == nil || $0.view == v.index }) else { continue }
            let job = jobs.remove(at: i)
            v.busy = true
            running[job.id] = job.export
            Task {
                await run(job, on: v)
                running[job.id] = nil; cancelled.remove(job.id)
                v.busy = false
                pump()
            }
        }
    }

    /// No App Nap while there is work; idle system sleep is held off only while an export runs. Nothing while idle, so a
    /// warm preview never keeps the Mac awake. Lowering waits 2 s, so an export doesn't flap between frames.
    private func updateActivity() {
        let busy = opening || !running.isEmpty || !jobs.isEmpty
        let level = !busy ? 0 : (running.values.contains(true) || jobs.contains { $0.export }) ? 2 : 1
        activityGeneration += 1
        if level >= activityLevel { setActivity(level); return }
        let g = activityGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { if let self, self.activityGeneration == g { self.setActivity(level) } }
        }
    }

    private func setActivity(_ level: Int) {
        guard level != activityLevel else { return }
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        activityLevel = level
        switch level {
        case 2: activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled, .latencyCritical],
                                                                 reason: "Exporting a VoxClip scene")
        case 1: activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                                 reason: "Drawing a VoxClip scene")
        default: break
        }
    }

    // MARK: open

    private func open(_ r: OpenRequest) async {
        guard request == nil else { Reply.send(.failed(Failure(kind: .badRequest, message: "already open"))); return }
        guard (1...4).contains(r.views), r.width > 0, r.height > 0, r.slotBytes == r.width * r.height * 4,
              r.slotCount > 0, r.slotBytes * r.slotCount <= frames.size,
              let data = r.sceneJSON.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: data) else {
            Reply.fatal(Failure(kind: .badRequest, message: "bad open request")); return
        }
        request = r; json = parsed
        opening = true; updateActivity()
        defer { opening = false; updateActivity() }
        let t0 = now()
        let deadline = Deadline(ms: r.readyMs, Failure(kind: .stalled, message: "ready and init(data) did not finish within \(r.readyMs / 1000) s",
                                                       seconds: Double(r.readyMs) / 1000, phase: "ready"))
        do {
            var rules: WKContentRuleList?
            if locks.on("blockAllRules") { rules = try await compileRules() }
            views = (0..<r.views).map { SceneView(index: $0, open: r, pack: pack, rules: rules, locks: locks) }
            for v in views {
                let i = v.index
                v.onTerminate = { Reply.fatal(Failure(kind: .pageCrashed, message: "the web process of view \(i) ended")) }
            }
            // All views load at once; each has its own web process.
            let loads = views.map { v in Task { @MainActor in try await v.load() } }
            for t in loads { try await t.value }
            Reply.send(.loaded)
            let inits = views.map { v in Task { @MainActor [self] in
                try await phase("ready") { try await v.readyInit(json: self.json) }
                _ = try await phase("paint") { try await v.snapshot() }
            } }
            for t in inits { try await t.value }
            deadline.disarm()
            opened = true
            var on = Locks.all.filter { locks.on($0) }
            if Self.sandboxed { on.append("appSandbox") }
            Reply.send(.opened(Opened(views: r.views, readyMs: (now() - t0) * 1000, scale: Double(views[0].scale),
                                      sandboxed: Self.sandboxed, locks: on)))
            pump()
        } catch {
            deadline.disarm()
            Reply.fatal(failure(error, id: nil, frame: nil, during: "loading the page"))
        }
    }

    private func compileRules() async throws -> WKContentRuleList {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-scene-rules-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let store = WKContentRuleListStore(url: dir),
              let list = try await store.compileContentRuleList(forIdentifier: "block-all", encodedContentRuleList: Scripts.blockAllRules) else {
            throw HelperError(failure: Failure(kind: .internalError, message: "content rules"))
        }
        return list
    }

    private func failure(_ error: Error, id: UInt64?, frame: Int?, during: String) -> Failure {
        if var f = (error as? HelperError)?.failure { f.id = id; f.frame = f.frame ?? frame; return f }
        return Failure(id: id, kind: .pageError, message: "\(during): \(error.localizedDescription)", frame: frame)
    }

    // MARK: jobs

    private func run(_ job: Job, on v: SceneView) async {
        guard let r = request else { return }
        switch job {
        case .frame(let f): await frame(f, v, r)
        case .probe(let p): await probe(p, v, r)
        case .reload(let rl): await reload(rl, v, r)
        case .burn(let b):
            // A burn that didn't run says so: the client's view match must not count it.
            let t = now()
            do {
                try await v.burn(ms: max(1, min(b.ms, 1000)))
                Reply.send(.burned(Done(id: b.id, ms: (now() - t) * 1000)))
            } catch { Reply.send(.failed(Failure(id: b.id, kind: .badRequest, message: "the burn did not run"))) }
        }
    }

    private func seek(_ v: SceneView, _ n: Int, id: UInt64, _ r: OpenRequest) async throws {
        guard v.current != n else { return }
        Reply.send(.began(Began(id: id, view: v.index, phase: "seek", frame: n)))
        let d = Deadline(ms: r.seekMs, Failure(id: id, kind: .stalled, message: "seek(\(n)) did not finish within \(r.seekMs / 1000) s",
                                               frame: n, seconds: Double(r.seekMs) / 1000, phase: "seek"))
        defer { d.disarm() }
        try await phase("seek") { try await v.seek(n) }
    }

    private func snap(_ v: SceneView, _ n: Int, id: UInt64, _ r: OpenRequest) async throws -> Bitmap {
        let d = Deadline(ms: r.snapshotMs, Failure(id: id, kind: .stalled, message: "painting frame \(n) did not finish within \(r.snapshotMs / 1000) s",
                                                   frame: n, seconds: Double(r.snapshotMs) / 1000, phase: "paint"))
        defer { d.disarm() }
        let img = try await phase("paint") { try await v.snapshot() }
        let t = now()
        defer { v.parts["bitmap", default: 0] += (now() - t) * 1000 }
        return Bitmap(img)
    }

    private func frame(_ f: FrameRequest, _ v: SceneView, _ r: OpenRequest) async {
        guard f.frame >= 0, f.frame < r.frameCount, f.slots.count == f.capture.slotCount,
              f.slots.allSatisfy({ $0 >= 0 && $0 < r.slotCount }), Set(f.slots).count == f.slots.count, f.capture.isWellFormed else {
            Reply.send(.failed(Failure(id: f.id, kind: .badRequest, message: "bad frame request"))); return
        }
        if cancelled.contains(f.id) { Reply.send(.cancelled(f.id)); return }
        let t0 = now()
        do {
            try await seek(v, f.frame, id: f.id, r)
            if cancelled.contains(f.id) { Reply.send(.cancelled(f.id)); return }
            Reply.send(.began(Began(id: f.id, view: v.index, phase: "paint", frame: f.frame)))
            let t1 = now()
            v.parts = [:]
            let base = UInt(bitPattern: frames.base), slotBytes = r.slotBytes, w = r.width, h = r.height, slots = f.slots
            let matted: [String]?
            switch f.capture {
            case .layers(let layers): matted = layers.map(\.rawValue)
            case .strays: matted = [""]   // every layer root hidden: whatever is left is paint outside the layers
            case .flat: matted = nil
            }
            switch f.capture {
            case .layers, .strays:
                var pairs: [(Bitmap, Bitmap)] = []
                var flip = false
                for l in matted ?? [] {
                    // Alternate the order, so each layer after the first needs one background change, not two.
                    let order = flip ? ["#fff", "#000"] : ["#000", "#fff"]; flip.toggle()
                    try await phase("paint") { try await v.show(layer: l, background: order[0]) }; let a = try await snap(v, f.frame, id: f.id, r)
                    try await phase("paint") { try await v.show(layer: l, background: order[1]) }; let b = try await snap(v, f.frame, id: f.id, r)
                    pairs.append(order[0] == "#000" ? (a, b) : (b, a))
                }
                let t2 = now()
                let ready = pairs, parts = v.parts
                // The matte runs off the main thread while this view starts on the next frame.
                matte.async {
                    let t3 = now()
                    for (i, (k, wt)) in ready.enumerated() {
                        PixelOps.matte(black: k.pointer, blackRowBytes: k.rowBytes, white: wt.pointer, whiteRowBytes: wt.rowBytes,
                                       width: w, height: h, into: UnsafeMutableRawPointer(bitPattern: base + UInt(slots[i] * slotBytes))!,
                                       dstRowBytes: w * 4)
                    }
                    Reply.send(.frameDone(FrameDone(id: f.id, view: v.index, seekMs: (t1 - t0) * 1000, snapshotMs: (t2 - t1) * 1000,
                                                    matteMs: (now() - t3) * 1000, parts: parts)))
                }
            case .flat(let background, let again):
                try await phase("paint") { try await v.show(layer: nil, background: background) }
                var shots = [try await snap(v, f.frame, id: f.id, r)]
                if let again {
                    try await Task.sleep(for: .milliseconds(max(0, min(again, 2000))))
                    shots.append(try await snap(v, f.frame, id: f.id, r))
                }
                let t2 = now()
                for (i, s) in shots.enumerated() {
                    PixelOps.copyRows(from: s.pointer, srcRowBytes: s.rowBytes, to: UnsafeMutableRawPointer(bitPattern: base + UInt(slots[i] * slotBytes))!,
                                      dstRowBytes: w * 4, width: w, height: h)
                }
                Reply.send(.frameDone(FrameDone(id: f.id, view: v.index, seekMs: (t1 - t0) * 1000, snapshotMs: (t2 - t1) * 1000, matteMs: 0, parts: v.parts)))
            }
        } catch {
            Reply.fatal(failure(error, id: f.id, frame: f.frame, during: "drawing frame \(f.frame)"))
        }
    }

    private func probe(_ p: ProbeRequest, _ v: SceneView, _ r: OpenRequest) async {
        do {
            let t0 = now()
            try await seek(v, p.frame, id: p.id, r)
            let seekMs = (now() - t0) * 1000
            Reply.send(.began(Began(id: p.id, view: v.index, phase: "paint", frame: p.frame)))
            try await phase("measure") { try await v.show(layer: nil, background: "transparent") }
            let d = Deadline(ms: r.snapshotMs * 3, Failure(id: p.id, kind: .stalled, message: "measuring frame \(p.frame) did not finish within \(r.snapshotMs * 3 / 1000) s",
                                                           frame: p.frame, phase: "measure"))
            defer { d.disarm() }
            let (dom, truncated) = try await phase("measure") { try await v.probe() }
            let counters = (try? await v.counters()) ?? "null"
            let obj: [String: Any] = ["dom": dom, "truncated": truncated, "counters": counters.count > 10_000 ? "null" : counters,
                                      "refused": v.handler.refused, "denied": v.fence.log, "seekMs": seekMs]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
            Reply.send(.probeResult(ProbeResult(id: p.id, json: json)))
        } catch {
            Reply.fatal(failure(error, id: p.id, frame: p.frame, during: "measuring frame \(p.frame)"))
        }
    }

    private func reload(_ rl: ReloadRequest, _ v: SceneView, _ r: OpenRequest) async {
        guard let data = rl.sceneJSON.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: data) else {
            Reply.send(.failed(Failure(id: rl.id, kind: .badRequest, message: "bad scene.json"))); return
        }
        let t0 = now()
        Reply.send(.began(Began(id: rl.id, view: v.index, phase: "ready", frame: -1)))
        let d = Deadline(ms: r.readyMs, Failure(id: rl.id, kind: .stalled, message: "ready and init(data) did not finish within \(r.readyMs / 1000) s",
                                                seconds: Double(r.readyMs) / 1000, phase: "ready"))
        do {
            v.current = nil
            try await phase("ready") { try await v.load() }
            try await phase("ready") { try await v.readyInit(json: parsed) }
            d.disarm()
            Reply.send(.reloaded(Done(id: rl.id, ms: (now() - t0) * 1000)))
        } catch {
            d.disarm()
            Reply.fatal(failure(error, id: rl.id, frame: nil, during: "reloading the page"))
        }
    }
}
