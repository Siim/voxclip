import Foundation
import CoreVideo
import Testing
import Synchronization
@testable import VoxClipSceneClient

/// The client side of a session: its writer, export, slots, previews, close, cancelled opens, descriptors, sleep and
/// liveness. Every process here was started by the code under test and is ended only by its own number.
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct SessionTests {
    func stamp(views: Int = 1, limits: SceneLimits = .standard, delayMs: Int? = nil) async throws -> SceneSession {
        try await SceneSession.open(SceneSpec(folder: Fixture.page(delayMs == nil ? "stamp" : "slow"), width: 1080, height: 1920, frameCount: 4096,
                                              sceneJSON: delayMs.map { Fixture.json(["delayMs": $0]) }, layers: [.front], views: views),
                                    helper: Fixture.helper, limits: limits)
    }

    /// Our end of the request pipe raises no SIGPIPE: a write to a helper that is gone (not reaped yet) fails quietly
    /// and reports itself. Without F_SETNOSIGPIPE this ends the test process.
    @Test func writingToAGoneHelperRaisesNoSignal() async throws {
        let frames = try SharedRegion.create(size: 4096), assets = try SharedRegion.create(size: 4096)
        let p = try HelperProcess.spawn(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], frames: frames, assets: assets)
        let broke = Mutex(false)
        p.onBroken { broke.withLock { $0 = true } }
        try await Task.sleep(for: .milliseconds(500))      // /usr/bin/true has exited; nobody reads the pipe
        for _ in 0..<3 { p.send(.quit) }
        #expect(await waitUntil(3) { broke.withLock { $0 } })
        let reaped = Mutex(false)
        p.readLoop(onMessage: { _ in }, onExit: { _ in reaped.withLock { $0 = true } })   // reaps our own child
        #expect(await waitUntil(3) { reaped.withLock { $0 } })
    }

    /// After a crash the request descriptor is closed and forgotten: closing the session later writes nothing into the
    /// file that now has the same number (round 1 sent quit through the old number).
    @Test func aReusedDescriptorNumberIsNeverWritten() async throws {
        let s = try await stamp()
        let old = try #require(s.core.process.requestDescriptor)
        s.sendTestCrash()
        #expect(await waitUntil(5) { s.core.process.hasExited && s.core.process.requestDescriptor == nil })
        let dir = Scratch()
        var opened: [Int32] = [], target: (Int32, String)?
        for i in 0..<64 {
            let path = dir.url.appendingPathComponent("f\(i)").path
            let fd = open(path, O_CREAT | O_WRONLY, 0o600)
            guard fd >= 0 else { break }
            opened.append(fd)
            if fd == old { target = (fd, path); break }
        }
        defer { opened.forEach { close($0) } }
        let (_, path) = try #require(target, "descriptor \(old) was not handed out again")
        await s.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect((try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) == 0, "close wrote into another file")
    }

    /// Export is pull-driven: a consumer that stops taking frames holds at most `ahead` frames (8 at most), and
    /// dropping the loop cancels the rest. Round 1 kept drawing into an unbounded buffer.
    @Test func aPausedConsumerHoldsAtMostEightFrames() async throws {
        let s = try await stamp(views: 4)
        let made = Mutex(0)
        var it = s.exportFrames(0..<400, layers: [.front], ahead: 50, makeBuffer: { _, _ in made.withLock { $0 += 1 }; return makeBuffer() }).makeAsyncIterator()
        let first = try await it.next()
        #expect(first?.index == 0)
        try await Task.sleep(for: .seconds(3))
        let held = made.withLock { $0 }
        #expect(held <= 9, "\(held) buffers made while the consumer paused")
        for n in 1..<5 { let f = try await it.next(); #expect(f?.index == n && stampValue(f!.buffers[0], row: 120) == n) }
        it = s.exportFrames(0..<1, layers: [.front], makeBuffer: { _, _ in makeBuffer() }).makeAsyncIterator()   // drops the old one
        try await Task.sleep(for: .milliseconds(500))
        #expect(await waitUntil(5) { s.core.state.withLock { $0.pending.isEmpty } }, "the dropped export left work running")
        let b = makeBuffer()
        try await s.render(frame: 77, layer: .front, into: b)
        #expect(stampValue(b, row: 120) == 77)
        await s.close()
    }

    /// Repeated layers are refused before any slot is taken (round 1 waited forever for slots that can't exist), and
    /// a cancelled waiter at the head lets the next one in at once.
    @Test func impossibleRequestsAreRefusedAndCancelledWaitersStepAside() async throws {
        let s = try await stamp(delayMs: 600)
        let t0 = Date()
        await #expect(throws: SceneError.self) { try await s.render(frame: 1, layers: [.front, .front, .front], into: [makeBuffer(), makeBuffer(), makeBuffer()]) }
        #expect(Date().timeIntervalSince(t0) < 1)
        // two slots: A takes one, C (two slots) waits at the head, D (one slot) waits behind it although one is free
        let a = Task { try await s.render(frame: 5, layer: .front, into: makeBuffer()) }
        try await Task.sleep(for: .milliseconds(150))
        let c = Task { try await s.render(frame: 6, capture: .flat(background: "#000", againAfterMs: 0), view: nil, preview: false) { _ in 0 } }
        try await Task.sleep(for: .milliseconds(100))
        let d = Task { try await s.render(frame: 7, layer: .front, into: makeBuffer()) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(s.core.state.withLock { $0.waiters.count } == 2)
        c.cancel()
        #expect(await waitUntil(0.2) { s.core.state.withLock { $0.waiters.isEmpty } }, "D still waits behind the cancelled C")
        _ = try await a.value; _ = try await d.value
        await #expect(throws: CancellationError.self) { _ = try await c.value }
        await s.close()
    }

    /// Scrubbing fast: of A (slow), B, C and D, only D is drawn into the shared buffer; nothing older lands after it.
    @Test func onlyTheNewestPreviewIsPublished() async throws {
        let s = try await stamp(delayMs: 300)
        let buf = BufferBox(makeBuffer())
        // Tasks don't start in the order they are made: each call starts once the one before has entered.
        func entered(_ n: UInt64) async { _ = await waitUntil(5) { s.core.state.withLock { $0.previewGeneration } >= n } }
        let a = Task { try await s.preview(frame: 1000, layers: [.front], into: [buf.b]) }
        await entered(1)
        try await Task.sleep(for: .milliseconds(80))
        let b = Task { try await s.preview(frame: 1001, layers: [.front], into: [buf.b]) }
        await entered(2)
        let c = Task { try await s.preview(frame: 1002, layers: [.front], into: [buf.b]) }
        await entered(3)
        let d = Task { try await s.preview(frame: 1003, layers: [.front], into: [buf.b]) }
        _ = try await d.value
        for t in [a, b, c] { _ = await t.result }
        try await Task.sleep(for: .milliseconds(700))
        #expect(stampValue(buf.b, row: 120) == 1003)
        var cancelled = 0
        for t in [a, b, c] { if case .failure(let e) = await t.result, e is CancellationError { cancelled += 1 } }
        print("older previews cancelled: \(cancelled) of 3")
        #expect(s.core.state.withLock { $0.previewID == nil && $0.pending.isEmpty })
        await s.close()
    }

    /// close() refuses new work at once and returns only after a copy into the caller's buffers has finished.
    @Test func closeWaitsForCopiesAndRefusesNewWork() async throws {
        let s = try await stamp()
        let inCopy = Mutex(false), copyEnded = Mutex<Date?>(nil)
        let r = Task {
            try await s.render(frame: 3, capture: .layers([.front]), view: nil, preview: false) { _ in
                inCopy.withLock { $0 = true }; Thread.sleep(forTimeInterval: 0.5); copyEnded.withLock { $0 = Date() }
            }
        }
        #expect(await waitUntil(10) { inCopy.withLock { $0 } })
        await s.close()
        let closed = Date()
        let ended = try #require(copyEnded.withLock { $0 })
        #expect(closed >= ended, "close returned \(ended.timeIntervalSince(closed)) s before the copy ended")
        _ = await r.result
        await #expect(throws: SceneError.closed) { try await s.render(frame: 4, layer: .front, into: makeBuffer()) }
        let one = makeBuffer()
        let s2 = try await SceneSession.open(SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 10, layers: [.behind, .front]),
                                             helper: Fixture.helper)
        await #expect(throws: SceneError.invalidRequest("pixel buffer 2 is given twice; each layer needs its own buffer")) {
            try await s2.render(frame: 1, layers: [.behind, .front], into: [one, one])
        }
        await s2.close()
    }

    /// A wrong second buffer: nothing is written into the first, and the session goes on.
    @Test func aBadBufferWritesNothing() async throws {
        let s = try await stamp()
        let good = makeBuffer(), bad = makeBuffer(1080, 1080)
        await #expect(throws: SceneError.self) { try await s.render(frame: 9, layers: [.front], into: [good, bad]) }
        #expect(stampValue(good, row: 120) == 0 && s.failure == nil)
        await s.close()
    }

    /// Cancelling an open ends the helper it started, at once; an open waiting at the gate never starts one.
    @Test func cancellingAnOpenEndsItsHelper() async throws {
        let mine = Set(childProcesses())
        let t = Task { try await SceneSession.open(SceneSpec(folder: Fixture.page("never"), width: 1080, height: 1920, frameCount: 1, layers: [.front]), helper: Fixture.helper) }
        #expect(await waitUntil(15) { !Set(childProcesses()).subtracting(mine).isEmpty }, "no helper started")
        let helper = try #require(Set(childProcesses()).subtracting(mine).first)
        try await Task.sleep(for: .milliseconds(500))
        let t0 = Date()
        t.cancel()
        await #expect(throws: CancellationError.self) { _ = try await t.value }
        #expect(Date().timeIntervalSince(t0) < 3, "cancel took \(Date().timeIntervalSince(t0)) s")
        #expect(await waitUntil(3) { !alive(helper) }, "helper \(helper) outlived its cancelled open")
    }

    /// A failed start leaves no descriptor or shared memory behind, however often it is tried.
    @Test func failedStartsLeakNothing() async throws {
        func fds() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1 }
        let missing = URL(fileURLWithPath: "/nonexistent/voxclip-scene")
        let spec = SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 10, layers: [.front])
        _ = try? await SceneSession.open(spec, helper: missing)
        let before = fds()
        for _ in 0..<40 { await #expect(throws: SceneError.self) { _ = try await SceneSession.open(spec, helper: missing) } }
        #expect(fds() <= before, "descriptors \(before) -> \(fds())")
    }

    /// A warm preview never keeps the Mac awake; only an export holds off idle sleep, and lets go when it ends.
    @Test func onlyAnExportHoldsOffSleep() async throws {
        let s = try await stamp(views: 2)
        // Every process of the scene: the helper and its web processes (the keep-awake navigation must not hold one).
        func held() -> Bool { s.watchedProcesses.contains { pid in assertions(of: pid).contains { $0.contains("PreventUserIdleSystemSleep") || $0.contains("PreventSystemSleep") } } }
        try await s.preview(frame: 3, layers: [.front], into: [makeBuffer()])
        try await Task.sleep(for: .seconds(3))
        #expect(!held(), "idle: \(s.watchedProcesses.flatMap { assertions(of: $0) })")
        let seen = Mutex(false)
        for try await f in s.exportFrames(0..<120, layers: [.front], makeBuffer: { _, _ in makeBuffer() }) where f.index % 20 == 10 {
            if held() { seen.withLock { $0 = true } }
        }
        #expect(seen.withLock { $0 }, "no sleep assertion during the export")
        #expect(await waitUntil(6) { !held() }, "still held after the export: \(assertions(of: s.helperPID))")
        await s.close()
    }

    /// An idle session is not taken for a hung helper: the liveness check runs per request, on a clock that stands
    /// still in sleep (round 1 compared every request with the last reply of the whole session).
    @Test func anIdleSessionIsNotTakenForAHungHelper() async throws {
        var l = SceneLimits.standard; l.answerBackstop = .seconds(10)
        let s = try await stamp(limits: l)
        try await Task.sleep(for: .seconds(12))
        let b = makeBuffer()
        try await s.render(frame: 42, layer: .front, into: b)
        #expect(stampValue(b, row: 120) == 42 && s.failure == nil)
        await s.close()
    }

    /// Who is counted for the scene's memory: the helper and each matched view, and again after a checker reload.
    @Test func theViewsAreMatchedAndMatchedAgainAfterAReload() async throws {
        let s = try await stamp(views: 2)
        let m = s.members
        print("members: \(m)")
        #expect(m.values.contains("helper") && m.values.contains("view 0") && m.values.contains("view 1"))
        #expect(!m.values.contains { $0.hasPrefix("candidate") })
        try await s.reload(view: 1, sceneJSON: "{}")
        #expect(s.viewProcesses[1] != nil && s.members.values.contains("view 1"), "\(s.members)")
        let b = makeBuffer()
        try await s.render(frame: 12, capture: .layers([.front]), view: 1, preview: false) { p in try PixelOps.copy(slot: p[0], width: 1080, height: 1920, into: b) }
        #expect(stampValue(b, row: 120) == 12)
        await s.close()
    }
}

/// Export's buffers, a failure in the middle, and cancelled calls (round 4). Each test fails on round 3's code.
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct ExportTests {
    func stamp(layers: [SceneLayer] = [.behind, .front], delayMs: Int? = nil) async throws -> SceneSession {
        try await SceneSession.open(SceneSpec(folder: Fixture.page(delayMs == nil ? "stamp" : "slow"), width: 1080, height: 1920, frameCount: 4096,
                                              sceneJSON: delayMs.map { Fixture.json(["delayMs": $0]) }, layers: layers),
                                    helper: Fixture.helper)
    }
    /// A buffer full of 0x5A, a byte no copy leaves behind (the copy writes every pixel).
    func marked(_ w: Int = 1080, _ h: Int = 1920) -> BufferBox {
        let b = makeBuffer(w, h)
        CVPixelBufferLockBaseAddress(b, []); memset(CVPixelBufferGetBaseAddress(b)!, 0x5A, CVPixelBufferGetDataSize(b)); CVPixelBufferUnlockBaseAddress(b, [])
        return BufferBox(b)
    }
    func untouched(_ x: BufferBox) -> Bool {
        CVPixelBufferLockBaseAddress(x.b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(x.b, .readOnly) }
        let p = CVPixelBufferGetBaseAddress(x.b)!.assumingMemoryBound(to: UInt8.self), n = CVPixelBufferGetDataSize(x.b)
        return stride(from: 0, to: n, by: 997).allSatisfy { p[$0] == 0x5A }
    }
    /// The message of an `invalidRequest`, "" if the call succeeded, the error otherwise.
    func refusal(_ body: () async throws -> Void) async -> String {
        do { try await body(); return "" } catch SceneError.invalidRequest(let m) { return m } catch { return "other: \(error)" }
    }

    /// One buffer handed out for two layers: refused before the frame starts, nothing written (round 3 copied front
    /// over behind and reported success).
    @Test func oneBufferForTwoLayersIsRefused() async throws {
        let s = try await stamp(), b = marked()
        var it = s.exportFrames(0..<4, layers: [.behind, .front], ahead: 1, makeBuffer: { _, _ in b.b }).makeAsyncIterator()
        let m = await refusal { _ = try await it.next() }
        #expect(m.contains("given twice"), "\(m)")
        #expect(untouched(b) && s.failure == nil)
        await s.close()
    }

    /// A pool that hands a buffer again while the frame that has it is still on its way: refused.
    @Test func aBufferOnItsWayIsNotGivenAgain() async throws {
        let s = try await stamp(), pool = [SceneLayer.behind: marked(), .front: marked()]
        var it = s.exportFrames(0..<8, layers: [.behind, .front], ahead: 2, makeBuffer: { _, l in pool[l]!.b }).makeAsyncIterator()
        let m = await refusal { _ = try await it.next() }
        #expect(m.contains("on its way"), "\(m)")
        #expect(s.failure == nil)
        await s.close()
    }

    /// A wrong-sized second buffer: refused before anything is copied, so the first one keeps its bytes (round 3 wrote
    /// the first layer, then failed on the second).
    @Test func aWrongSizedBufferWritesNothing() async throws {
        let s = try await stamp(), good = marked(), small = marked(540, 960)
        var it = s.exportFrames(0..<2, layers: [.behind, .front], ahead: 1, makeBuffer: { _, l in l == .behind ? good.b : small.b }).makeAsyncIterator()
        let m = await refusal { _ = try await it.next() }
        #expect(m.contains("540x960"), "\(m)")
        #expect(untouched(good))
        await s.close()
    }

    /// A repeated or unopened layer list is refused before the first buffer is made (round 3 made one per entry first).
    @Test(arguments: [[SceneLayer.front, .front], [.front, .under]]) func aBadLayerListMakesNoBuffer(layers: [SceneLayer]) async throws {
        let s = try await stamp(layers: [.front]), made = Mutex(0)
        var it = s.exportFrames(0..<2, layers: layers, makeBuffer: { _, _ in made.withLock { $0 += 1 }; return makeBuffer() }).makeAsyncIterator()
        let m = await refusal { _ = try await it.next() }
        #expect(!m.isEmpty && !m.hasPrefix("other"), "\(m)")
        #expect(made.withLock { $0 } == 0)
        await s.close()
    }

    /// A failure in the middle: `next()` cancels the frames on their way and waits for them before it throws, so no
    /// copy into the caller's buffers happens after it (round 3 threw while copies were still under way). The copies of
    /// frames 1 to 3 are held for 3 s each; the factory fails at frame 4, while they are under way.
    @Test func aFailureInTheMiddleWaitsForTheFramesOnTheirWay() async throws {
        struct Empty: Error {}
        let s = try await stamp(layers: [.front])
        let started = Mutex(0), copied = Mutex<[Date]>([])
        var it = s.exportFrames(0..<8, layers: [.front], ahead: 4, makeBuffer: { n, _ in if n == 4 { throw Empty() }; return makeBuffer() },
                                beforeCopy: { n in
                                    guard n >= 1 else { return }
                                    started.withLock { $0 += 1 }; Thread.sleep(forTimeInterval: 3); copied.withLock { $0.append(Date()) }
                                }).makeAsyncIterator()
        _ = try await it.next()
        #expect(await waitUntil(20) { started.withLock { $0 } >= 1 }, "no copy got under way")
        var threwAt = Date.distantPast
        do { _ = try await it.next(); Issue.record("no failure") } catch is Empty { threwAt = Date() }
        try await Task.sleep(for: .seconds(4))
        let late = copied.withLock { $0 }.filter { $0 > threwAt }
        #expect(late.isEmpty, "\(late.count) copies ended after next() threw")
        await s.close()
    }

    /// A cancelled export starts no new frame (round 3 made buffers and started a frame first).
    @Test func aCancelledExportStartsNoNewFrame() async throws {
        let s = try await stamp(layers: [.front]), made = Mutex(0)
        let t = Task { () -> (Int, Int, Bool) in
            var it = s.exportFrames(0..<100, layers: [.front], ahead: 1, makeBuffer: { _, _ in made.withLock { $0 += 1 }; return makeBuffer() }).makeAsyncIterator()
            _ = try await it.next()
            let before = made.withLock { $0 }
            withUnsafeCurrentTask { $0?.cancel() }
            var cancelled = false
            do { _ = try await it.next() } catch is CancellationError { cancelled = true }
            return (before, made.withLock { $0 }, cancelled)
        }
        let (before, after, cancelled) = try await t.value
        #expect(cancelled && after == before, "made \(before) then \(after)")
        await s.close()
    }

    /// A preview whose task was already cancelled takes no number, so it can't cancel the newest one (round 3 let it
    /// replace the newest and then threw itself).
    @Test func aCancelledPreviewDoesNotReplaceTheNewest() async throws {
        let s = try await stamp(layers: [.front], delayMs: 300), buf = BufferBox(makeBuffer())
        let newest = Task { try await s.preview(frame: 1003, layers: [.front], into: [buf.b]) }
        _ = await waitUntil(5) { s.core.state.withLock { $0.previewGeneration } >= 1 }
        let stale = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await s.preview(frame: 1, layers: [.front], into: [buf.b]); return false } catch { return error is CancellationError }
        }
        #expect(await stale.value)
        _ = try await newest.value
        #expect(stampValue(buf.b, row: 120) == 1003 && s.core.state.withLock { $0.previewGeneration } == 1)
        await s.close()
    }
}

/// The keep-awake navigation (doc/spec/scenes.md section 11): a windowless page's process stays at foreground priority, at rest and at work.
/// Read with `ps` in the tests only.
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct AwakeTests {
    @Test func thePageStaysAtForegroundPriority() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 4096, layers: [.front]),
                                            helper: Fixture.helper)
        let view = try #require(s.viewProcesses[0], "not matched: \(s.core.state.withLock { $0.matchNotes }), members \(s.members)")
        try await s.render(frame: 1, layer: .front, into: makeBuffer())
        try await Task.sleep(for: .seconds(5))
        let rest = priority(view)
        let sample = Task { try? await Task.sleep(for: .seconds(1)); return priority(view) }
        for try await _ in s.exportFrames(0..<60, layers: [.front], makeBuffer: { _, _ in makeBuffer() }) {}
        let work = await sample.value
        print("web process priority: at rest \(rest), at work \(work) (load \(loadAverage()))")
        #expect(rest >= 31 && work >= 31, "rest \(rest), work \(work): napping is 4")
        await s.close()
        // Control: without the keep-awake navigation (test builds only) the same page naps.
        let off = try await SceneSession.open(SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 4096, layers: [.front]),
                                              helper: Fixture.helper, limits: .standard, check: false, extraArguments: ["--test-disable", "keepAwake"])
        if let v = off.viewProcesses[0] {
            try await Task.sleep(for: .seconds(5))
            let napping = priority(v)
            print("without it: at rest \(napping)")
            withKnownIssue("a hosted macOS 26 runner lets no page nap", isIntermittent: true) {
                #expect(napping < 31, "the control did not nap: \(napping)")
            }
        } else { Issue.record("control view not matched: \(off.core.state.withLock { $0.matchNotes })") }
        await off.close()
    }

    /// WebKit keeps a loading page at foreground priority for only about 30 s per navigation. A preview left idle longer
    /// naps (fine: it saves power), and the next frame must not: it starts a fresh keep-awake navigation. (Keeping the
    /// first one stopped exactly here: the next seek ran at priority 4 and hit the 60 s backstop at a busy Mac.)
    @Test(.enabled(if: SceneTestHost.longTests, "naps 40 s before its frame; set VOXCLIP_SCENE_LONG_TESTS=1"))
    func theFirstFrameAfterALongPauseRunsAwake() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 4096, layers: [.front]),
                                            helper: Fixture.helper)
        let view = try #require(s.viewProcesses[0], "not matched: \(s.core.state.withLock { $0.matchNotes }), members \(s.members)")
        try await s.render(frame: 1, layer: .front, into: makeBuffer())
        try await Task.sleep(for: .seconds(40))
        let idle = priority(view)
        let t0 = Date()
        // Every 50 ms while the frame is drawn: when the page's priority comes back up.
        let sample = Task { () -> [(Int, Int)] in
            var out: [(Int, Int)] = []
            while !Task.isCancelled, out.count < 200 { out.append((Int(Date().timeIntervalSince(t0) * 1000), priority(view))); try? await Task.sleep(for: .milliseconds(50)) }
            return out
        }
        try await s.render(frame: 2, layer: .front, into: makeBuffer())
        let took = Date().timeIntervalSince(t0)
        sample.cancel()
        let seen = await sample.value, up = seen.first { $0.1 >= 31 }
        print("after 40 s idle: \(idle); the next frame took \(took) s, its page at 31 or more from \(up.map { "\($0.0) ms" } ?? "never") (load \(loadAverage())): \(seen.prefix(12).map { "\($0.0):\($0.1)" })")
        #expect(up != nil, "the first frame after the pause ran napping: \(seen.map(\.1))")
        #expect(took < 15)
        await s.close()
    }

    /// The page's own loads keep working while it is kept awake: pictures from data: and from the folder, a fetch of a
    /// file. (Allowing the navigation and holding its response instead made every one of them fail.)
    @Test func thePageStillLoadsWhileAwake() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("loads"), width: 1080, height: 1080, frameCount: 3, layers: [.front]),
                                            helper: Fixture.helper)
        try await Task.sleep(for: .seconds(2))
        let p = try SceneChecker.parse(try await s.probe(view: 0, frame: 1))
        await s.close()
        let said = (p.dom["texts"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        for k in ["data img=ok", "file img=ok", "fetch file=ok"] { #expect(said.contains { $0.hasPrefix(k) }, "\(k): \(said)") }
    }

    /// A page that calls window.stop() in every seek ends the keep-awake navigation; the next job starts it again, so
    /// the next frame does not run napping (at a busy Mac it would starve into the 60 s backstop).
    @Test func windowStopDoesNotSlowTheNextFrame() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("stopper"), width: 1080, height: 1920, frameCount: 10, layers: [.front]),
                                            helper: Fixture.helper)
        let view = try #require(s.viewProcesses[0], "not matched: \(s.core.state.withLock { $0.matchNotes }), members \(s.members)")
        try await s.render(frame: 1, layer: .front, into: makeBuffer())
        try await Task.sleep(for: .seconds(5))
        let rested = priority(view)
        let sample = Task { try? await Task.sleep(for: .milliseconds(150)); return priority(view) }
        let t0 = Date()
        try await s.render(frame: 2, layer: .front, into: makeBuffer())
        let took = Date().timeIntervalSince(t0), during = await sample.value
        print("after window.stop(): at rest \(rested), during the next frame \(during), frame took \(took) s (load \(loadAverage()))")
        #expect(during >= 31, "the next frame ran at priority \(during)")
        #expect(took < 15)
        await s.close()
    }
}

/// The scheduling priority `ps` shows for one process (read-only); -1 if it is gone.
func priority(_ pid: Int32) -> Int {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-o", "pri=", "-p", "\(pid)"]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
}

func loadAverage() -> String { var l = [Double](repeating: 0, count: 3); getloadavg(&l, 3); return String(Int(l[0])) }

/// Process numbers of this test process's children (libproc, read-only).
func childProcesses() -> [Int32] {
    var pids = [pid_t](repeating: 0, count: 256)
    let n = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return n > 0 ? Array(pids.prefix(Int(n))).filter { $0 > 0 } : []
}

/// The power assertions `pmset -g assertions` lists for one process (read-only).
func assertions(of pid: Int32) -> [String] {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["-g", "assertions"]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return out.split(separator: "\n").map(String.init).filter { $0.contains("pid \(pid)(") }
}
