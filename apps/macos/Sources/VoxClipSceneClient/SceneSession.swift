import Foundation
import CoreVideo
import Synchronization

/// Opens (and checker reloads) are serialised across the whole app, so the WebKit processes that appear meanwhile can be
/// attributed to that helper (there is no public API that names a web view's process). A waiting caller can cancel.
actor OpenGate {
    static let shared = OpenGate()
    private var busy = false
    private var waiters: [(id: UInt64, cont: CheckedContinuation<Void, Error>)] = []
    private var next: UInt64 = 0

    func acquire() async throws {
        try Task.checkCancellation()
        if !busy { busy = true; return }
        next += 1
        let id = next
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()) } else { waiters.append((id, c)) }
            }
        } onCancel: {
            Task { await self.drop(id) }
        }
    }

    private func drop(_ id: UInt64) {
        if let i = waiters.firstIndex(where: { $0.id == id }) { waiters.remove(at: i).cont.resume(throwing: CancellationError()) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().cont.resume() }
    }
}

/// Set once by a cancellation handler; read by the code that would otherwise start work for a cancelled caller.
/// One call's cancellation: the slot wait and the request it may be in. Nothing is remembered after the call ends.
final class CancelToken: Sendable {
    private let state = Mutex<(cancelled: Bool, request: UInt64?, waiter: UInt64?)>((false, nil, nil))
    /// Records the request id; false if the caller is already cancelled.
    func attach(request id: UInt64) -> Bool { state.withLock { s in s.request = id; return !s.cancelled } }
    func attach(waiter id: UInt64?) { state.withLock { $0.waiter = id } }
    /// Marks cancelled; returns what to cancel.
    func cancel() -> (request: UInt64?, waiter: UInt64?) { state.withLock { s in s.cancelled = true; return (s.request, s.waiter) } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
}

/// Shared state of one helper: requests in flight, frame slots, the watchdog. Owned by `SceneSession` and the reader thread.
final class SessionCore: Sendable {
    let spec: SceneSpec
    let limits: SceneLimits
    let process: HelperProcess
    let frames: SharedRegion
    let slotBytes: Int
    let slotCount: Int
    let helperIdentity: ProcStats.Identity?

    struct Pending {
        var cont: CheckedContinuation<HelperMessage, Error>?
        var slots: [Int]
        var cancelled: Bool
        var pictures = 1
        /// Uptime of the last sign of progress on this request (sent, began a phase).
        var progress: Double
    }
    /// What a view is doing now, and the processor time its web process had used when it started.
    struct Run { var id: UInt64; var phase: String; var frame: Int; var cpu0: Double?; var pictures: Int }
    struct Waiter { var id: UInt64; var count: Int; var cont: CheckedContinuation<[Int], Error> }
    struct State {
        var nextID: UInt64 = 1
        var free: [Int]
        var waiters: [Waiter] = []
        var pending: [UInt64: Pending] = [:]
        var failure: SceneError?
        var closing = false
        var copying = 0
        var copyWaiters: [CheckedContinuation<Void, Never>] = []
        var loaded: CheckedContinuation<Void, Error>?
        var opened: CheckedContinuation<Opened, Error>?
        var openedInfo: Opened?
        var gotLoaded = false
        var exitStatus: Int32?
        var monitor: DispatchSourceTimer?
        /// Every process counted for the scene's memory, with what it is ("view 0", "GPU", "helper", "candidate").
        var members: [ProcStats.Identity: String] = [:]
        var peakScene: UInt64 = 0
        var peakProcess: UInt64 = 0
        /// While the helper loads its page: WebKit processes that existed before it started, and when it started.
        var openWindow: (before: Set<pid_t>, wallStart: Double)?
        var lastScan = 0.0
        var viewProc: [Int: ProcStats.Identity] = [:]
        var running: [Int: Run] = [:]
        /// During opening: processor time of each candidate web process when first seen.
        var readyCPU: [ProcStats.Identity: Double] = [:]
        /// Processor time of each matched view's process when it last finished work.
        var idleCPU: [Int: Double] = [:]
        var previewGeneration: UInt64 = 0
        var previewID: UInt64?
        var previewToken: CancelToken?
        /// Most processor time any one candidate web process used for ready and init.
        var readyCPUUsed: Double?
        /// How each view was matched, for tests and logs: per try, the leader and the runner-up.
        var matchNotes: [String] = []
        /// Processes that may be a view's (its match was not sure), with their footprint when the match ended: their
        /// growth since then counts toward the scene's memory.
        var uncertain: [ProcStats.Identity: UInt64] = [:]
    }
    let state: Mutex<State>
    private let exited = Mutex<[@Sendable () -> Void]>([])
    /// Previews copy into the caller's buffers one at a time, newest wins.
    let publish = NSLock()

    init(spec: SceneSpec, limits: SceneLimits, process: HelperProcess, frames: SharedRegion, slotBytes: Int, slotCount: Int,
         openWindow: (Set<pid_t>, Double)) {
        self.spec = spec; self.limits = limits; self.process = process; self.frames = frames; self.slotBytes = slotBytes
        self.slotCount = slotCount
        helperIdentity = ProcStats.startTime(process.pid).map { ProcStats.Identity(pid: process.pid, start: $0) }
        var s = State(free: Array(0..<slotCount))
        s.openWindow = openWindow
        if let h = helperIdentity { s.members[h] = "helper" }
        state = Mutex(s)
    }

    // MARK: lifecycle

    func start() {
        process.onBroken { [weak self] in self?.fail(.helperCrashed("its request pipe closed")) }
        process.readLoop(onMessage: { [self] in handle($0) }, onExit: { [self] status in exitedWith(status) })
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.watchdog() }
        state.withLock { $0.monitor = t }
        t.resume()
    }

    private func exitedWith(_ status: Int32) {
        let tail = process.stderrTail.split(separator: "\n").suffix(3).joined(separator: " | ")
        let closing = state.withLock { s -> Bool in s.exitStatus = status; return s.closing }
        if !closing {
            fail(.helperCrashed(HelperProcess.describe(status: status) + (tail.isEmpty ? "" : ": " + String(tail.prefix(300)))))
        } else {
            fail(.closed)
        }
        let waiters = exited.withLock { w -> [@Sendable () -> Void] in let x = w; w = []; return x }
        waiters.forEach { $0() }
    }

    /// Waits until the helper has been reaped, or `seconds` pass. True if it was reaped.
    func waitForExit(seconds: Double) async -> Bool {
        if process.hasExited { return true }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let once = Once()
            let resume: @Sendable () -> Void = { if once.fire() { c.resume() } }
            exited.withLock { $0.append(resume) }
            if process.hasExited { resume() }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { resume() }
        }
        return process.hasExited
    }

    /// Marks the session failed (first error wins), ends the helper by its process number, and answers every waiter.
    func fail(_ error: SceneError) {
        var conts: [CheckedContinuation<HelperMessage, Error>] = []
        var waiters: [Waiter] = []
        var loaded: CheckedContinuation<Void, Error>?
        var opened: CheckedContinuation<Opened, Error>?
        let first = state.withLock { s -> Bool in
            guard s.failure == nil else { return false }
            s.failure = error
            for (k, p) in s.pending { if let c = p.cont { conts.append(c) }; s.pending[k]?.cont = nil }
            waiters = s.waiters; s.waiters = []
            loaded = s.loaded; s.loaded = nil
            opened = s.opened; s.opened = nil
            s.monitor?.cancel(); s.monitor = nil
            return true
        }
        guard first else { return }
        process.kill()
        conts.forEach { $0.resume(throwing: error) }
        waiters.forEach { $0.cont.resume(throwing: error) }
        loaded?.resume(throwing: error)
        opened?.resume(throwing: error)
        releaseMemoryIfIdle()
    }

    /// Unmaps the frame slots once the session has failed and nobody is copying out of them.
    private func releaseMemoryIfIdle() {
        let idle = state.withLock { $0.failure != nil && $0.copying == 0 }
        if idle { frames.release() }
    }

    var failure: SceneError? { state.withLock { $0.failure } }
    var readyCPUUsed: Double? { state.withLock { $0.readyCPUUsed } }

    // MARK: watchdog

    /// While the helper loads its page, every WebKit process that appears is counted for the scene: there is no way
    /// yet to tell it from another app's (opens are serialised inside VoxClip). The view match replaces this.
    private func scanOpenWindow(force: Bool) {
        let t = ProcStats.now()
        let scan: (Set<pid_t>, Double)? = state.withLock { s in
            guard let w = s.openWindow, force || t - s.lastScan >= 0.1 else { return nil }
            s.lastScan = t; return w
        }
        guard let (before, wallStart) = scan else { return }
        let fresh = ProcStats.webKitProcesses().filter { !before.contains($0.key) && $0.value.start >= wallStart - 0.05 }
        state.withLock { s in
            guard s.openWindow != nil else { return }
            for (pid, p) in fresh {
                let id = ProcStats.Identity(pid: pid, start: p.start)
                if s.members[id] == nil { s.members[id] = "candidate " + p.name }
                if p.name.contains("WebContent"), s.readyCPU[id] == nil { s.readyCPU[id] = ProcStats.cpuSeconds(pid) ?? 0 }
            }
        }
    }

    private func watchdog() {
        let t = ProcStats.now()
        scanOpenWindow(force: false)
        let (members, failed, opening, readyCPU, uncertain) = state.withLock { ($0.members, $0.failure != nil, $0.openedInfo == nil, $0.readyCPU, $0.uncertain) }
        if failed { return }
        // Memory: the helper and every process counted for it, together.
        var sum: UInt64 = 0, top: UInt64 = 0
        for (id, _) in members where id.alive {
            guard let f = ProcStats.footprint(id.pid) else { continue }
            sum += f; top = max(top, f)
        }
        // A view whose process is not known for sure: what every process it could be has grown by since the match.
        for (id, base) in uncertain where id.alive {
            if let f = ProcStats.footprint(id.pid), f > base { sum += f - base }
        }
        state.withLock { $0.peakScene = max($0.peakScene, sum); $0.peakProcess = max($0.peakProcess, top) }
        if sum > limits.sceneMemoryBytes {
            fail(.sceneMemory(megabytes: Int(sum >> 20), limit: Int(limits.sceneMemoryBytes >> 20))); return
        }
        // ready + init: processor time of each candidate web process since it was first seen.
        if opening {
            for (id, c0) in readyCPU where id.alive {
                if let c = ProcStats.cpuSeconds(id.pid), c - c0 > seconds(limits.ready) {
                    fail(.readyTimeout(seconds: seconds(limits.ready))); return
                }
            }
        }
        // The seek, paint and reload limits count the processor time of the view's own web process, so a busy Mac doesn't
        // stop a healthy page. A view whose process is unknown has only the helper's clock backstops.
        let (runs, procs, idle, pending) = state.withLock { ($0.running, $0.viewProc, $0.idleCPU, $0.pending) }
        for (view, run) in runs {
            guard let id = procs[view], id.alive, let c0 = run.cpu0, let c = ProcStats.cpuSeconds(id.pid) else { continue }
            let limit = run.phase == "seek" ? seconds(limits.seek) : run.phase == "ready" ? seconds(limits.ready)
                : seconds(limits.snapshot) * Double(run.pictures)
            if c - c0 > limit {
                switch run.phase {
                case "seek": fail(.seekTimeout(frame: run.frame, seconds: limit))
                case "ready": fail(.readyTimeout(seconds: limit))
                default: fail(.snapshotTimeout(frame: run.frame, seconds: limit))
                }
                return
            }
        }
        // Between requests the page should rest: processor time while nothing is asked counts too.
        for (view, c0) in idle where runs[view] == nil {
            guard let id = procs[view], id.alive, let c = ProcStats.cpuSeconds(id.pid) else { continue }
            if c - c0 > seconds(limits.betweenFrames) { fail(.busyBetweenFrames(seconds: seconds(limits.betweenFrames))); return }
        }
        // A request with no sign of progress for a long time: the helper stopped answering (its backstops come first).
        let backstop = seconds(limits.answerBackstop)
        if pending.values.contains(where: { t - $0.progress > backstop }) {
            fail(.helperCrashed("it gave no sign of progress on a request for \(Int(backstop)) s"))
        }
    }

    /// The helper has loaded its page: no more processes are attributed to it by time. One last scan first: under load
    /// the 0.1 s scans can miss a page that loads in between, and a view left without candidates is never matched.
    func closeOpenWindow() { scanOpenWindow(force: true); state.withLock { $0.openWindow = nil } }
    /// A checker reload: processes that appear meanwhile are counted again until the view is matched anew.
    func reopenWindow(before: Set<pid_t>, wallStart: Double) { state.withLock { $0.openWindow = (before, wallStart); $0.lastScan = 0 } }

    /// Fresh WebKit processes counted so far, by kind.
    var candidates: [ProcStats.Identity: String] { state.withLock { s in s.members.filter { $0.value.hasPrefix("candidate ") } } }

    /// After the views were matched: count the helper, each matched view's process, and the GPU and network processes
    /// only where exactly one of each kind appeared. Ambiguous ones are another app's as likely as ours: not counted.
    func adopt(views: [Int: ProcStats.Identity], uncertain: Set<ProcStats.Identity> = [], candidates: [ProcStats.Identity: String],
               keep: [ProcStats.Identity: String] = [:]) {
        var members = keep
        if let h = helperIdentity { members[h] = "helper" }
        for (v, id) in views { members[id] = "view \(v)" }
        let others = candidates.filter { !$0.value.contains("WebContent") }
        for kind in Set(others.values) {
            let same = others.filter { $0.value == kind }
            if same.count == 1, let id = same.first?.key { members[id] = String(kind.dropFirst("candidate com.apple.WebKit.".count)) }
        }
        let cpu = views.mapValues { ProcStats.cpuSeconds($0.pid) ?? 0 }
        let fresh = uncertain.map { ($0, ProcStats.footprint($0.pid) ?? 0) }
        state.withLock { s in
            s.members = members
            s.viewProc = views
            var u = s.uncertain.filter { id, _ in !views.values.contains(id) && id.alive }
            for (id, f) in fresh where u[id] == nil { u[id] = f }
            s.uncertain = u
            s.readyCPU = [:]
            for (v, c) in cpu where s.running[v] == nil { s.idleCPU[v] = c }
        }
    }

    // MARK: replies

    private func handle(_ msg: HelperMessage) {
        switch msg {
        case .loaded:
            let c = state.withLock { s -> CheckedContinuation<Void, Error>? in s.gotLoaded = true; let c = s.loaded; s.loaded = nil; return c }
            c?.resume()
        case .opened(let o):
            let used = state.withLock { $0.readyCPU }.compactMap { id, c0 in ProcStats.cpuSeconds(id.pid).map { $0 - c0 } }.max()
            let c = state.withLock { s -> CheckedContinuation<Opened, Error>? in
                s.openedInfo = o; s.readyCPUUsed = used; let c = s.opened; s.opened = nil; return c
            }
            c?.resume(returning: o)
        case .began(let b):
            state.withLock { s in
                let cpu = s.viewProc[b.view].flatMap { $0.alive ? ProcStats.cpuSeconds($0.pid) : nil }
                s.running[b.view] = Run(id: b.id, phase: b.phase, frame: b.frame, cpu0: cpu, pictures: s.pending[b.id]?.pictures ?? 1)
                s.pending[b.id]?.progress = ProcStats.now()
            }
        case .frameDone(let d): finish(d.id, msg)
        case .probeResult(let r): finish(r.id, msg)
        case .reloaded(let d): finish(d.id, msg)
        case .burned(let d): finish(d.id, msg)
        case .cancelled(let id): finish(id, nil, error: CancellationError())
        case .failed(let f):
            if f.isFatal { fail(f.sceneError) }
            else if let id = f.id { finish(id, nil, error: f.sceneError) }
        }
    }

    /// Ends one request. A frame that finished normally keeps its slots for the caller to copy out; any other end frees them.
    private func finish(_ id: UInt64, _ msg: HelperMessage?, error: Error? = nil) {
        var cont: CheckedContinuation<HelperMessage, Error>?
        state.withLock { s in
            for (v, r) in s.running where r.id == id {
                s.running[v] = nil
                if let p = s.viewProc[v], p.alive { s.idleCPU[v] = ProcStats.cpuSeconds(p.pid) ?? s.idleCPU[v] }
            }
            if s.previewID == id { s.previewID = nil }
            guard let p = s.pending.removeValue(forKey: id) else { return }
            cont = p.cont
            if p.cancelled || cont == nil || msg == nil { freeSlots(p.slots, &s) }
        }
        guard let cont else { return }
        if let msg { cont.resume(returning: msg) } else { cont.resume(throwing: error ?? SceneError.closed) }
    }

    /// Gives free slots to waiters in order. A waiter that was cancelled is already gone from the list.
    private func freeSlots(_ slots: [Int], _ s: inout State) {
        s.free.append(contentsOf: slots)
        grant(&s)
    }

    private func grant(_ s: inout State) {
        while let w = s.waiters.first, s.free.count >= w.count {
            s.waiters.removeFirst()
            let take = Array(s.free.prefix(w.count)); s.free.removeFirst(w.count)
            w.cont.resume(returning: take)
        }
    }

    func releaseSlots(_ slots: [Int]) { state.withLock { freeSlots(slots, &$0) } }

    // MARK: requests

    func nextID() -> UInt64 { state.withLock { s in let i = s.nextID; s.nextID += 1; return i } }

    /// Refuses new work once the session is closing or failed.
    private func refusal(_ s: State) -> Error? { s.failure ?? (s.closing ? SceneError.closed : nil) }

    func acquireSlots(_ n: Int, token: CancelToken) async throws -> [Int] {
        guard n <= slotCount else { throw SceneError.invalidRequest("\(n) slots at once, the session has \(slotCount)") }
        let id = nextID()
        token.attach(waiter: id)
        defer { token.attach(waiter: nil) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<[Int], Error>) in
                state.withLock { s in
                    if let e = refusal(s) { c.resume(throwing: e); return }
                    if token.isCancelled { c.resume(throwing: CancellationError()); return }
                    if s.waiters.isEmpty && s.free.count >= n {
                        let take = Array(s.free.prefix(n)); s.free.removeFirst(n); c.resume(returning: take)
                    } else { s.waiters.append(Waiter(id: id, count: n, cont: c)) }
                }
            }
        } onCancel: {
            cancel(token)
        }
    }

    /// Cancels a call wherever it is: waiting for slots (the next waiter may then fit at once) or in a request.
    func cancel(_ token: CancelToken) {
        let (request, waiter) = token.cancel()
        if let waiter {
            state.withLock { s in
                if let i = s.waiters.firstIndex(where: { $0.id == waiter }) {
                    s.waiters.remove(at: i).cont.resume(throwing: CancellationError())
                    grant(&s)
                }
            }
        }
        if let request { cancel(request) }
    }

    /// Sends a request and waits for its reply. `slots` belong to the helper until it answers.
    func request(_ id: UInt64, slots: [Int], pictures: Int = 1, token: CancelToken = CancelToken(), _ message: ClientMessage) async throws -> HelperMessage {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<HelperMessage, Error>) in
                let early: Error? = state.withLock { s in
                    if let e = refusal(s) { freeSlots(slots, &s); return e }
                    if !token.attach(request: id) { freeSlots(slots, &s); return CancellationError() }
                    s.pending[id] = Pending(cont: c, slots: slots, cancelled: false, pictures: pictures, progress: ProcStats.now())
                    return nil
                }
                if let early { c.resume(throwing: early); return }
                process.send(message)
            }
        } onCancel: {
            cancel(token)
        }
    }

    /// Answers the caller at once; the slots stay with the helper until it confirms. Never waits for pipe space.
    func cancel(_ id: UInt64) {
        var cont: CheckedContinuation<HelperMessage, Error>?
        state.withLock { s in
            guard var p = s.pending[id], !p.cancelled else { return }
            p.cancelled = true; cont = p.cont; p.cont = nil; s.pending[id] = p
        }
        if let cont { cont.resume(throwing: CancellationError()); process.send(.cancel(id)) }
    }

    /// Runs `body` with pointers to the frame's slots, then frees them. Refused once the session is closing, so
    /// nothing is written into the caller's buffers after `close()` returns.
    func withSlots<T>(_ slots: [Int], _ body: ([UnsafeRawPointer]) throws -> T) throws -> T {
        try state.withLock { s in
            if let e = refusal(s) { freeSlots(slots, &s); throw e }
            s.copying += 1
        }
        defer {
            let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.copying -= 1; freeSlots(slots, &s)
                guard s.copying == 0 else { return [] }
                let w = s.copyWaiters; s.copyWaiters = []; return w
            }
            waiters.forEach { $0.resume() }
            releaseMemoryIfIdle()
        }
        return try body(slots.map { UnsafeRawPointer(frames.base + $0 * slotBytes) })
    }

    // MARK: previews

    /// A new preview: it supersedes every older one, running or waiting for slots.
    func beginPreview(_ token: CancelToken) -> UInt64 {
        let (gen, oldID, oldToken) = state.withLock { s -> (UInt64, UInt64?, CancelToken?) in
            s.previewGeneration += 1
            let o = (s.previewGeneration, s.previewID, s.previewToken)
            s.previewID = nil; s.previewToken = token
            return o
        }
        if let oldID { cancel(oldID) }
        if let oldToken { cancel(oldToken) }
        return gen
    }

    /// Whether `gen` is still the newest preview; records its request id while it is.
    func isCurrentPreview(_ gen: UInt64, id: UInt64? = nil) -> Bool {
        state.withLock { s in
            guard s.previewGeneration == gen else { return false }
            if let id { s.previewID = id }
            return true
        }
    }

    /// Copies a preview out under the publication lock, only while it is still the newest.
    func publishPreview<T>(_ gen: UInt64, _ slots: [Int], _ body: ([UnsafeRawPointer]) throws -> T) throws -> T {
        publish.lock()
        defer { publish.unlock() }
        guard isCurrentPreview(gen) else { releaseSlots(slots); throw CancellationError() }
        return try withSlots(slots, body)
    }

    // MARK: open

    func waitLoaded() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let now: Result<Void, Error>? = state.withLock { s in
                if let f = s.failure { return .failure(f) }
                if s.gotLoaded { return .success(()) }
                s.loaded = c; return nil
            }
            if let now { c.resume(with: now) }
        }
    }

    func waitOpened() async throws -> Opened {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Opened, Error>) in
            let now: Result<Opened, Error>? = state.withLock { s in
                if let f = s.failure { return .failure(f) }
                if let o = s.openedInfo { return .success(o) }
                s.opened = c; return nil
            }
            if let now { c.resume(with: now) }
        }
    }

    /// Ends the helper: no new work from here on, copies into the caller's buffers finish first, then a polite quit
    /// (only to a helper that is still well), then SIGKILL by process number after `grace` seconds.
    func close(grace: Double) async {
        let (already, healthy) = state.withLock { s -> (Bool, Bool) in let a = s.closing; s.closing = true; return (a, s.failure == nil) }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now = state.withLock { s -> Bool in if s.copying == 0 { return true }; s.copyWaiters.append(c); return false }
            if now { c.resume() }
        }
        if !already && healthy && !process.hasExited { process.send(.quit) }
        if !(await waitForExit(seconds: grace)) { process.kill(); _ = await waitForExit(seconds: 5) }
        fail(.closed)
        releaseMemoryIfIdle()
    }

    /// From `deinit` and cancelled opens: no waiting.
    func terminate() {
        state.withLock { $0.closing = true }
        process.kill()
        fail(.closed)
    }
}

/// Fires once.
final class Once: Sendable {
    private let done = Mutex(false)
    func fire() -> Bool { done.withLock { d in let was = d; d = true; return !was } }
}

func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }

/// Runs blocking work (file reads) on a global queue instead of the caller's executor.
func offExecutor<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in
        DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result { try work() }) }
    }
}
