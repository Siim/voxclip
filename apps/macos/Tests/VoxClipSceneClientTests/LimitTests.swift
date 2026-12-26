import Foundation
import CoreVideo
import Testing
import AppKit
@testable import VoxClipSceneClient

/// Limits, crashes and the helper's lifetime. Every process here was started by the code under test or by the test,
/// and is ended only by the number its start returned.
// 45 minutes, not 10: the opt-in 5,000-frame run took 17 to 28 at load 120 to 215 (2026-12-25).
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(45))) struct LimitTests {
    func runaway(_ mode: String, limits: SceneLimits = .standard) async throws -> SceneSession {
        try await SceneSession.open(SceneSpec(folder: Fixture.page("runaway"), width: 1080, height: 1920, frameCount: 10,
                                              sceneJSON: Fixture.json(["mode": mode]), layers: [.front]), helper: Fixture.helper, limits: limits)
    }

    /// A page stuck in a loop: seek times out after 1 s, the client ends the helper by its pid, its web process goes too.
    @Test func endlessLoopIsStoppedByItsProcessNumber() async throws {
        let s = try await runaway("loop")
        let helper = s.helperPID, web = s.watchedProcesses
        #expect(!web.isEmpty)
        let t0 = Date()
        await #expect(throws: SceneError.seekTimeout(frame: 1, seconds: 1)) { try await s.render(frame: 1, layer: .front, into: makeBuffer()) }
        let took = Date().timeIntervalSince(t0)
        #expect(took < 2.5, "the request ended after \(took) s")
        #expect(await waitUntil(2) { !alive(helper) }, "helper \(helper) still alive")
        #expect(await waitUntil(3) { web.allSatisfy { !alive($0) } }, "web processes \(web) still alive")
        #expect(s.core.process.hasExited)
        #expect(!s.core.frames.isMapped, "shared memory was not released")
        // later calls get the same error
        await #expect(throws: SceneError.seekTimeout(frame: 1, seconds: 1)) { try await s.render(frame: 2, layer: .front, into: makeBuffer()) }
    }

    /// The limit counts the page's processor time: a seek that waits 1.5 s without working is slow, not runaway.
    /// One that never resolves is stopped by the wall-clock backstop (60x the limit; the limit is lowered here to keep it short).
    @Test func idleWaitIsAllowedHangIsStoppedByTheBackstop() async throws {
        let wait = try await runaway("wait")
        #expect(wait.viewProcesses.count == 1, "the view's web process was not matched")
        let t0 = Date()
        try await wait.render(frame: 1, layer: .front, into: makeBuffer())
        #expect(Date().timeIntervalSince(t0) > 1.4)
        await wait.close()
        var l = SceneLimits.standard; l.seek = .milliseconds(50)
        let hang = try await runaway("hang", limits: l)
        let t1 = Date()
        await #expect(throws: SceneError.stalled(phase: "seek", frame: 1, seconds: 3)) { try await hang.render(frame: 1, layer: .front, into: makeBuffer()) }
        let took = Date().timeIntervalSince(t1)
        #expect(took > 2.9 && took < 4.5, "stopped after \(took) s")
        #expect("\(hang.failure!)".contains("clock time"), "the backstop says it is not a processor-time limit")
    }

    /// A page that allocates without end, in timers or inside one seek: stopped at the memory limit, 1.5 GB in an app. The
    /// seek gets half of that here: it has one second of processor time, which no caller can raise (`SceneLimits`), and a
    /// hosted runner used it up before the page held 1.5 GB.
    @Test(arguments: [("memory", 768), ("memory-async", 1536)]) func memoryLimit(mode: String, megabytes: Int) async throws {
        var l = SceneLimits.standard; l.sceneMemoryBytes = UInt64(megabytes) << 20
        let s = try await runaway(mode, limits: l)
        let web = s.watchedProcesses
        do {
            try await s.render(frame: 1, layer: .front, into: makeBuffer())
            _ = await waitUntil(8) { s.failure != nil }
        } catch {}
        print("\(mode) (load \(loadAverage())): match \(s.core.state.withLock { $0.matchNotes })")
        guard case .sceneMemory(let mb, let limit)? = s.failure else { Issue.record("ended with \(String(describing: s.failure))"); return }
        #expect(limit == megabytes && mb > megabytes && mb < megabytes + 1064, "stopped at \(mb) MB of \(megabytes)")
        #expect(await waitUntil(3) { web.allSatisfy { !alive($0) } })
    }

    /// Round 4: a view whose process the match can't be sure of (here: no tries at all). Its candidates are kept, and
    /// their growth since the open counts, so a page that keeps allocating between jobs is still stopped at 1.5 GB
    /// (round 3 dropped every candidate of an unmatched view, and the page could grow without limit).
    @Test func anUncertainViewStillCountsItsMemory() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("runaway"), width: 1080, height: 1920, frameCount: 10,
                                                      sceneJSON: Fixture.json(["mode": "memory-async"]), layers: [.front]),
                                            helper: Fixture.helper, limits: .standard, check: false, extraArguments: [], matchTries: 0)
        #expect(s.viewProcesses[0] == nil && !s.core.state.withLock { $0.uncertain }.isEmpty)
        do { try await s.render(frame: 1, layer: .front, into: makeBuffer()) } catch {}
        _ = await waitUntil(20) { s.failure != nil }
        guard case .sceneMemory(let mb, _)? = s.failure else { Issue.record("ended with \(String(describing: s.failure))"); await s.close(); return }
        #expect(mb > 1536 && mb < 2600, "stopped at \(mb) MB")
        await s.close()
    }

    /// init(data) stuck in a loop: stopped once it has used the ready limit in processor time, long before the backstop.
    @Test func busyInitIsStoppedByProcessorTime() async throws {
        var l = SceneLimits.standard; l.ready = .seconds(1)
        let t0 = Date()
        await #expect(throws: SceneError.readyTimeout(seconds: 1)) { _ = try await runaway("initloop", limits: l) }
        #expect(Date().timeIntervalSince(t0) < 4)
    }

    /// Memory is watched from the moment the helper starts: a page that allocates while its script loads, before ready,
    /// is stopped at the scene's 1.5 GB (helper and web processes together). Round 1 watched only after the views were
    /// matched, so this page ran into the 60 s ready backstop instead.
    @Test func memoryWhileLoadingIsStopped() async throws {
        let t0 = Date()
        do {
            _ = try await SceneSession.open(SceneSpec(folder: Fixture.page("hog"), width: 1080, height: 1920, frameCount: 1, layers: [.front]),
                                            helper: Fixture.helper)
            Issue.record("the page should have been stopped")
        } catch let e as SceneError {
            guard case .sceneMemory(let mb, let limit) = e else { Issue.record("ended with \(e)"); return }
            #expect(limit == 1536 && mb > 1536 && mb < 2600, "stopped at \(mb) MB")
        }
        #expect(Date().timeIntervalSince(t0) < 40, "took \(Date().timeIntervalSince(t0)) s")
    }

    /// Work between frames counts too: a page that keeps a core busy through a message port after its first frame is
    /// stopped once it has used 5 s of processor time with nothing asked of it.
    @Test func workBetweenFramesIsStopped() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("idle"), width: 1080, height: 1920, frameCount: 2, sceneJSON: Data("{}".utf8),
                                                      layers: [.front]), helper: Fixture.helper)
        #expect(s.viewProcesses.count == 1, "the view's web process was not matched")
        try await s.preview(frame: 0, layers: [.front], into: [makeBuffer()])
        let t0 = Date()
        #expect(await waitUntil(44) { s.failure != nil }, "still running after 44 s")
        #expect(s.failure == .busyBetweenFrames(seconds: 5), "\(String(describing: s.failure))")
        let took = Date().timeIntervalSince(t0)
        #expect(took >= 4.9, "stopped after \(took) s: earlier than 5 s of processor time is possible")
    }

    /// A ready that never resolves uses no processor time: the wall-clock backstop (6x ready) ends it. The limit is
    /// lowered to keep it short, to three times what opening a page costs here: the web process's own start counts, 1.25 s
    /// on a hosted runner and next to nothing on a fast Mac (2026-12-27).
    @Test func readyThatNeverResolvesTimesOut() async throws {
        let normal = try await runaway("wait")
        let cost = normal.core.readyCPUUsed ?? 0
        await normal.close()
        let ready = max(1, Int((3 * cost).rounded(.up)))
        print("opening a page used \(cost) s of processor time (load \(loadAverage())); ready limit \(ready) s")
        try #require(ready < 10, "opening a page alone comes near the app's own limit of 10 s")
        var l = SceneLimits.standard; l.ready = .seconds(ready)
        let t0 = Date()
        await #expect(throws: SceneError.stalled(phase: "ready", frame: nil, seconds: Double(6 * ready))) {
            _ = try await SceneSession.open(SceneSpec(folder: Fixture.page("never"), width: 1080, height: 1920, frameCount: 1, layers: [.front]),
                                            helper: Fixture.helper, limits: l)
        }
        #expect(Date().timeIntervalSince(t0) < Double(6 * ready) + 3)
    }

    /// The helper crashes in the middle of an export; the next session starts clean.
    @Test func crashInTheMiddleThenACleanStart() async throws {
        let spec = SceneSpec(folder: Fixture.page("graphics"), width: 1080, height: 1920, frameCount: 844, views: 2)
        let s = try await SceneSession.open(spec, helper: Fixture.helper)
        var got = 0
        do {
            for try await f in s.exportFrames(0..<200, layers: [.behind, .front], makeBuffer: { _, _ in makeBuffer() }) {
                got += 1
                if f.index == 40 { s.sendTestCrash() }
            }
            Issue.record("the export should have failed")
        } catch let e as SceneError {
            guard case .helperCrashed(let why) = e else { Issue.record("wrong error \(e)"); return }
            // Whichever the client sees first: the helper's end, or its pipe closing.
            #expect(why.contains("SIGABRT") || why.contains("its request pipe closed"), "\(why)")
        }
        #expect(got >= 40 && got < 200)
        #expect(!s.core.frames.isMapped)
        let again = try await SceneSession.open(spec, helper: Fixture.helper)
        let b1 = makeBuffer(), b2 = makeBuffer()
        try await again.render(frame: 354, layers: [.behind, .front], into: [b1, b2])
        #expect(bytes(b2).contains { $0 != 0 })
        await again.close()
        #expect(!alive(again.helperPID))
    }

    /// Two scenes open at once, each in its own helper, drawing at the same time without mixing.
    @Test func twoScenesAtOnce() async throws {
        async let a = SceneSession.open(SceneSpec(folder: Fixture.page("stamp"), width: 1080, height: 1920, frameCount: 4096, layers: [.front]), helper: Fixture.helper)
        async let b = SceneSession.open(SceneSpec(folder: Fixture.page("slow"), width: 1080, height: 1920, frameCount: 4096, layers: [.front]), helper: Fixture.helper)
        let (sa, sb) = try await (a, b)
        #expect(sa.helperPID != sb.helperPID)
        #expect(Set(sa.watchedProcesses).isDisjoint(with: sb.watchedProcesses), "\(sa.watchedProcesses) vs \(sb.watchedProcesses)")
        try await withThrowingTaskGroup(of: Bool.self) { g in
            for i in 0..<40 {
                g.addTask {
                    let f = 100 + i * 37, buf = makeBuffer()
                    if i % 2 == 0 { try await sa.render(frame: f, layer: .front, into: buf); return stampValue(buf, row: 120) == f }
                    try await sb.render(frame: f, layer: .front, into: buf); return stampValue(buf, row: 120) == f
                }
            }
            for try await ok in g { #expect(ok) }
        }
        await sa.close(); await sb.close()
    }

    /// Preview: a newer frame cancels an older one that is still drawing; the newer one comes back right.
    @Test func previewCancelsTheOlderFrame() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("slow"), width: 1080, height: 1920, frameCount: 4096,
                                                      sceneJSON: Fixture.json(["delayMs": 400]), layers: [.front]), helper: Fixture.helper)
        let old = BufferBox(makeBuffer()), new = BufferBox(makeBuffer())
        let t0 = Date()
        let first = Task { try await s.preview(frame: 1234, layers: [.front], into: [old.b]) }
        try await Task.sleep(for: .milliseconds(100))
        let t1 = Date()
        let second = Task { try await s.preview(frame: 2345, layers: [.front], into: [new.b]) }
        let r1 = await first.result
        let cancelledAfter = Date().timeIntervalSince(t1)
        _ = try await second.value
        #expect(throws: CancellationError.self) { try r1.get() }
        #expect(cancelledAfter < 0.1, "the older preview ended \(cancelledAfter) s after the newer one was asked for")
        #expect(stampValue(new.b, row: 120) == 2345)
        #expect(stampValue(old.b, row: 120) == 0, "the cancelled frame must not write into its buffer")
        // a plain cancelled task too, and the session goes on
        let t = Task { try await s.render(frame: 99, layer: .front, into: makeBuffer()) }
        try await Task.sleep(for: .milliseconds(50)); t.cancel()
        let tr = await t.result
        #expect(throws: CancellationError.self) { try tr.get() }
        let b = makeBuffer()
        try await s.render(frame: 77, layer: .front, into: b)
        #expect(stampValue(b, row: 120) == 77)
        print("preview cancel: total \(Date().timeIntervalSince(t0)) s")
        await s.close()
    }

    /// close() ends the helper at once; dropping the session without close() ends it too.
    @Test func closeAndDropEndTheHelper() async throws {
        let spec = SceneSpec(folder: Fixture.page("patches"), width: 1080, height: 1920, frameCount: 1, layers: [.front])
        let s = try await SceneSession.open(spec, helper: Fixture.helper)
        let pid = s.helperPID, web = s.watchedProcesses
        let t0 = Date()
        await s.close()
        #expect(!alive(pid) && Date().timeIntervalSince(t0) < 2.5)
        #expect(await waitUntil(2) { web.allSatisfy { !alive($0) } })
        var dropped: SceneSession? = try await SceneSession.open(spec, helper: Fixture.helper)
        let pid2 = dropped!.helperPID
        dropped = nil
        #expect(await waitUntil(3) { !alive(pid2) }, "helper outlived its dropped session")
    }

    /// If VoxClip dies, its helpers end: a stand-in parent (scene-test-parent hold) is killed by its pid; its helper follows.
    @Test func helperEndsWithItsParent() async throws {
        let p = Process()
        p.executableURL = Fixture.buildFolder.appendingPathComponent("scene-test-parent")
        p.arguments = ["hold", Fixture.helper.path, Fixture.page("patches").path]
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        var line = ""
        let end = Date().addingTimeInterval(20)
        while !line.contains("\n") && Date() < end { line += String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self) }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "HELPER", let helper = Int32(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) else {
            p.terminate(); Issue.record("no helper pid: \(line)"); return
        }
        #expect(alive(helper))
        kill(p.processIdentifier, SIGKILL)   // our own child, by its number
        p.waitUntilExit()
        let t0 = Date()
        #expect(await waitUntil(3) { !alive(helper) }, "helper \(helper) outlived its parent")
        print("helper ended \(Date().timeIntervalSince(t0)) s after its parent")
    }

    /// No window on screen, no Dock icon, never active.
    /// Round 4: a page that replaces its own document between two jobs (here from a timer after frame 1). The new
    /// document never ran ready or init; its loop's second hello ends the view, so frame 2 fails with our sentence
    /// (round 3 drew frame 2 from the new document and reported success).
    @Test func aDocumentReplacedBetweenJobsEndsTheView() async throws {
        let page = Scratch()
        page.write("index.html", """
        <!doctype html><html><body style="margin:0;background:transparent"><div data-layer="front"><p id="t" style="font:80px sans-serif;color:#fff">x</p></div>
        <script>window.scene={ready:Promise.resolve(),init(){},seek(n){document.getElementById('t').textContent='frame '+n;
        if(n===1)setTimeout(()=>{document.open();document.write('<!doctype html><body><p>other</p><script>window.scene={ready:Promise.resolve(),init(){},seek(){}}<\\/script></body>');document.close()},100)}};</script>
        </body></html>
        """)
        page.write("scene.json", "{}")
        let s = try await SceneSession.open(SceneSpec(folder: page.url, width: 1080, height: 1920, frameCount: 10, layers: [.front]), helper: Fixture.helper)
        try await s.render(frame: 1, layer: .front, into: makeBuffer())
        try await Task.sleep(for: .seconds(1))
        do {
            try await s.render(frame: 2, layer: .front, into: makeBuffer())
            Issue.record("drew frame 2 from a document that never ran init")
        } catch { #expect("\(error)".contains("replaced its own document"), "\(error)") }
        await s.close()
    }

    @Test func noWindowNoDockNoFocus() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("graphics"), width: 1080, height: 1920, frameCount: 844, views: 2),
                                            helper: Fixture.helper)
        for n in [10, 354, 656] { try await s.render(frame: n, layers: [.behind, .front], into: [makeBuffer(), makeBuffer()]) }
        let pids = Set(s.watchedProcesses)
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let mine = list.filter { pids.contains(($0[kCGWindowOwnerPID as String] as? Int32) ?? -1) }
        #expect(!mine.contains { ($0[kCGWindowIsOnscreen as String] as? Bool) == true }, "\(mine)")
        let app = NSRunningApplication(processIdentifier: s.helperPID)
        #expect(app == nil || app?.activationPolicy == .prohibited)
        #expect(app?.isActive != true)
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier != s.helperPID)
        await s.close()
    }

    /// 5,000 frames in a row without growing memory: the helper, the snapshots, the matte and the shared memory keep
    /// nothing. A static page, so the page's own garbage doesn't blur the result (scene-bench long measures the graphics
    /// page too). Both are compared with themselves at frame 1,000: before the first frame the helper hasn't touched its
    /// shared frames yet, so a start taken there counts them as growth. Opt-in (one to three minutes on a quiet Mac, 17 to
    /// 28 at load 120 to 215): VOXCLIP_SCENE_LONG_TESTS=1.
    @Test(.enabled(if: SceneTestHost.longTests, "a long run (5,000 frames, one to three minutes); set VOXCLIP_SCENE_LONG_TESTS=1"))
    func fiveThousandFrames() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("patches"), width: 1080, height: 1920, frameCount: 844, views: 4),
                                            helper: Fixture.helper)
        let pids = s.watchedProcesses, helperPID = s.helperPID
        func footprint() -> Double { Double(pids.compactMap { ProcStats.footprint($0) }.reduce(0, +)) / 1048576 }
        func helper() -> Double { Double(ProcStats.footprint(helperPID) ?? 0) / 1048576 }
        let helperAtOpen = helper()
        var done = 0, at1000 = 0.0, helperAt1000 = 0.0, samples: [String] = []
        while done < 5000 {
            for try await _ in s.exportFrames(0..<min(844, 5000 - done), layers: [.behind, .front], makeBuffer: { _, _ in makeBuffer() }) {
                done += 1
                if done % 500 == 0 { samples.append("\(done): \(Int(footprint())) MB, helper \(Int(helper())) MB") }
                if done == 1000 { at1000 = footprint(); helperAt1000 = helper() }
            }
        }
        let end = footprint(), helperEnd = helper()
        print("5000 frames: helper \(Int(helperAtOpen)) MB at open; " + samples.joined(separator: "; "))
        #expect(end - at1000 < 64, Comment(rawValue: String(format: "grew %.0f MB from frame 1000 to 5000", end - at1000)))
        #expect(helperEnd - helperAt1000 < 32,
                Comment(rawValue: String(format: "the helper grew %.0f MB from frame 1000 to 5000 (%.0f to %.0f MB)",
                                         helperEnd - helperAt1000, helperAt1000, helperEnd)))
        await s.close()
    }
}

final class BufferBox: @unchecked Sendable { let b: CVPixelBuffer; init(_ b: CVPixelBuffer) { self.b = b } }
