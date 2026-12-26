import CoreMedia
import Foundation
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

#if DEBUG
/// A real export when something goes wrong (scene plan 4b, Prove; the look notes): the helper killed in the middle, Stop
/// while preparing, drawn frames over the cache's limit, a hostile page. Each test counts and ends only helpers its own
/// export started, the ones that drew into its own data folder (`SceneDrawQueue.started(drawingInto:)`, test builds only),
/// so suites running beside it don't count. The recording and the `good` page are `SceneCompositeTests`'.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
struct SceneExportProofTests {
    /// The helpers that drew into the cache of the data folder `data`: the ones its export started.
    static func started(in data: URL) -> [Int32] { SceneDrawQueue.started(drawingInto: data.appendingPathComponent("Cache", isDirectory: true)) }

    /// A new data folder with `page` stored and allowed; its digest.
    static func data(_ page: String = "good") throws -> (folder: URL, digest: String) {
        let data = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
        let digest = try assets.store(ScenesFixture.page(page))
        try assets.allow(digest)
        return (data, digest)
    }

    static func export(_ request: RenderRequest, to out: URL, progress: @escaping @Sendable (ExportProgress) -> Void = { _ in }) async throws {
        _ = try await AVExporter(appVersion: "0.1.0").export(ExportJob(render: request, outputURL: out), progress: progress)
    }

    /// Waits up to 5 s for every helper in `pids` to end.
    static func ended(_ pids: [Int32]) async -> Bool {
        for _ in 0..<100 { if !pids.contains(where: alive) { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return false
    }

    /// The helper killed after the first chunk: the queue starts it once more and the export finishes, complete.
    @Test func aHelperKilledInTheMiddleIsStartedOnceMore() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(data: ["run": "killed-once"], dataFolder: data.folder)
        let killed = Mutex<[Int32]>([])
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        // Once the first chunk is written (its two layers) and before the last: the masks are made beside the drawing, so
        // the progress alone no longer says which part is done.
        let scenes = data.folder.appendingPathComponent("Cache/scenes", isDirectory: true)
        let written: @Sendable () -> Int = { ((FileManager.default.enumerator(atPath: scenes.path)?.allObjects as? [String]) ?? []).filter { $0.hasSuffix(".vxsf") }.count }
        try await Self.export(request, to: out) { p in
            guard p.phase == .preparing, (1..<4).contains(written()), let pid = Self.started(in: data.folder).last else { return }
            let first = killed.withLock { k -> Bool in guard k.isEmpty else { return false }; k.append(pid); return true }
            if first { kill(pid, SIGKILL) }
        }
        let started = Self.started(in: data.folder)
        #expect(killed.withLock { $0.count } == 1 && started.count == 2, "killed \(killed.withLock { $0 }), started \(started)")
        #expect(FileManager.default.fileExists(atPath: out.path))
        let graph = try await CompositionBuilder().build(request)
        let scene = try #require(graph.scene)
        for chunk in 0..<2 { #expect(scene.store.hasChunk(scene.keys[0].value, .behind, chunk: chunk) && scene.store.hasChunk(scene.keys[0].value, .front, chunk: chunk)) }
        #expect(await Self.ended(started), "no helper is left running")
    }

    /// later.md: a helper another suite starts while an export runs is not the export's (this test process stands in for
    /// it, still running). The export's count and "no helper is left" take only the helpers that drew into its own cache.
    @Test func aHelperOfAnotherSuiteIsNotTheExports() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(data: ["run": "beside"], dataFolder: data.folder)
        let other = ScenesFixture.temporary("other-suite").appendingPathComponent("Cache/scenes", isDirectory: true)
        let told = Mutex(false)
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        try await Self.export(request, to: out) { p in
            guard p.phase == .preparing, told.withLock({ t in defer { t = true }; return !t }) else { return }
            SceneDrawQueue.everyStarted.withLock { $0.append((getpid(), other)) }
        }
        let started = Self.started(in: data.folder)
        #expect(started.count == 1 && !started.contains(getpid()), "started \(started)")
        #expect(await Self.ended(started), "no helper of the export is left running")
    }

    /// A helper that dies again: the export fails in plain words and leaves no file and no helper.
    @Test func aHelperThatDiesTwiceFailsTheExportInPlainWords() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(data: ["run": "killed-twice"], dataFolder: data.folder)
        let killed = Mutex<Set<Int32>>([])
        let watcher = Task {
            while !Task.isCancelled {
                for pid in Self.started(in: data.folder) where killed.withLock({ $0.insert(pid).inserted }) { kill(pid, SIGKILL) }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { watcher.cancel() }
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        let error = await #expect(throws: VoxClipError.self) { try await Self.export(request, to: out) }
        if case .exportFailed(let message)? = error {
            print("the export's words: \(message)")
            #expect(message.hasPrefix("The scene helper ended unexpectedly"), "\(message)")
        } else { Issue.record("not the export's words: \(String(describing: error))") }
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(killed.withLock { $0.count } == 2, "started \(Self.started(in: data.folder))")
        #expect(await Self.ended(Self.started(in: data.folder)))
    }

    /// Stop while the scene is prepared: the export ends at once with no file and no helper; what was drawn stays.
    @Test func stopWhilePreparingLeavesNoFileAndNoHelper() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(data: ["run": "stopped"], dataFolder: data.folder)
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        let stop = Mutex<(@Sendable () -> Void)?>(nil), stoppedAt = Mutex<Date?>(nil)
        let task = Task { try await Self.export(request, to: out) { p in
            guard p.phase == .preparing, let f = p.fraction, f > 0, stoppedAt.withLock({ $0 == nil }) else { return }
            stoppedAt.withLock { $0 = Date() }
            stop.withLock { $0 }?()
        } }
        stop.withLock { $0 = { task.cancel() } }
        await #expect(throws: CancellationError.self) { try await task.value }
        let took = Date().timeIntervalSince(try #require(stoppedAt.withLock { $0 }))
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(await Self.ended(Self.started(in: data.folder)))
        let graph = try await CompositionBuilder().build(request)
        let scene = try #require(graph.scene)
        #expect(scene.store.hasChunk(scene.keys[0].value, .behind, chunk: 0), "the chunk drawn before Stop stays")
        print(String(format: "Stop while preparing: the export ended %.2f s later (load %@)", took, SceneDrawTests.load()))
    }

    /// Drawn frames over the cache's limit: a cleaning pass during an export removes older keys, never the export's own,
    /// and the export finishes; once it is over, its frames can go too.
    @Test func overTheCachesLimitTheFramesInUseStay() async throws {
        let data = try Self.data()
        let first = try await SceneCompositeTests.request(data: ["run": "older"], dataFolder: data.folder)
        try await Self.export(first, to: ScenesFixture.temporary("out").appendingPathComponent("first.mp4"))
        let older = try #require(try await CompositionBuilder().build(first).scene).keys[0].value
        let second = try await SceneCompositeTests.request(data: ["run": "newer"], dataFolder: data.folder)
        let newer = try #require(try await CompositionBuilder().build(second).scene).keys[0].value
        let store = SceneFrameStore(cache: data.folder.appendingPathComponent("Cache", isDirectory: true))
        let cleaned = Task { () -> [String] in
            // The moment the newer export has drawn its first chunk, a pass with room for nothing.
            while !store.hasChunk(newer, .behind, chunk: 0) { try? await Task.sleep(for: .milliseconds(20)) }
            return await store.evict(limitBytes: 1)
        }
        let out = ScenesFixture.temporary("out").appendingPathComponent("second.mp4")
        try await Self.export(second, to: out)
        let removed = await cleaned.value
        #expect(removed == [older], "removed \(removed)")
        #expect(FileManager.default.fileExists(atPath: out.path))
        #expect(await store.evict(limitBytes: 1) == [newer], "no export holds it any more")
        #expect(store.keys().isEmpty)
    }

    /// A hostile page from the helper's fixtures in a real export: nothing reaches this Mac's listener, nothing is written
    /// outside the page, and the export finishes or fails in plain words.
    @Test func aHostilePageGetsNowhereInAnExport() async throws {
        let canary = ExportCanary()
        let data = try Self.data("seal")
        let outside = ScenesFixture.temporary("outside")
        try Data("PNG".utf8).write(to: outside.appendingPathComponent("secret.png"))
        var request = try await SceneCompositeTests.request(layers: [.front], dataFolder: data.folder)
        let base = try #require(request.scene)
        let page = ScenesFixture.json(["tcp": Int(canary.tcpPort), "udp": Int(canary.udpPort), "phase": "write",
                                       "outside": outside.appendingPathComponent("secret.png").path])
        request.scene = SceneRenderInput(sceneId: "hostile", asset: data.digest, folder: SceneRenderInput.folder(asset: data.digest, dataRoot: data.folder),
                                         cache: base.cache, layers: [.front], shape: base.shape, beats: base.beats,
                                         groups: base.groups.map { SceneGroup(frames: $0.frames, beats: $0.beats, data: page) },
                                         fps: base.fps, frameCount: base.frameCount, width: base.width, height: base.height, captions: .shown)
        let out = ScenesFixture.temporary("out").appendingPathComponent("hostile.mp4")
        var outcome = "finished"
        do { try await Self.export(request, to: out) } catch VoxClipError.exportFailed(let message) { outcome = "failed: \(message)" }
        try await Task.sleep(for: .milliseconds(1500))   // late packets
        print("a hostile page in an export: \(outcome)")
        #expect(canary.hits.isEmpty, "canary hits: \(canary.hits)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["secret.png"])
        #expect(try Data(contentsOf: outside.appendingPathComponent("secret.png")) == Data("PNG".utf8))
        #expect(outcome == "finished" ? FileManager.default.fileExists(atPath: out.path) : !FileManager.default.fileExists(atPath: out.path))
        #expect(await Self.ended(Self.started(in: data.folder)))
    }

    /// Two exports and a preview of one scene at once (the review's missing tests): both files are complete (an export
    /// lacking a layer fails), every chunk is drawn, the preview ends ready, and no helper is left.
    @MainActor @Test func twoExportsAndAPreviewOfOneSceneAtOnce() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(data: ["run": "together"], dataFolder: data.folder)
        let outs = (0..<2).map { ScenesFixture.temporary("out").appendingPathComponent("clip-\($0).mp4") }
        let controller = PreviewPlayerController()
        defer { controller.close() }
        controller.sceneDrawer.quiet = .zero
        try await controller.load(request)
        try await controller.seek(to: 50.0 / 30, exact: true)
        async let first: Void = Self.export(request, to: outs[0])
        async let second: Void = Self.export(request, to: outs[1])
        _ = try await (first, second)
        #expect(outs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        let graph = try await CompositionBuilder().build(request)
        let scene = try #require(graph.scene)
        for chunk in 0..<2 { #expect(scene.store.hasChunk(scene.keys[0].value, .behind, chunk: chunk) && scene.store.hasChunk(scene.keys[0].value, .front, chunk: chunk)) }
        let end = Date().addingTimeInterval(600)
        while controller.sceneState != .ready, Date() < end { try await Task.sleep(for: .milliseconds(100)) }
        #expect(controller.sceneState == .ready, "\(controller.sceneState)")
        controller.close()
        #expect(await Self.ended(Self.started(in: data.folder)), "no helper is left running")
    }

    /// Stop at each stage of an export with a scene (the review's missing tests): before its session opens, once a chunk
    /// is written, once a person mask is, and while it encodes. It ends with no file and no helper; what was made stays.
    @Test(arguments: ["opening", "writing", "masking", "encoding"]) func stopAtEachStage(_ stage: String) async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(data: ["run": "stop-\(stage)"], dataFolder: data.folder)
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        let cache = data.folder.appendingPathComponent("Cache", isDirectory: true)
        let files: @Sendable (String) -> Int = { suffix in
            ((FileManager.default.enumerator(atPath: cache.path)?.allObjects as? [String]) ?? []).filter { $0.hasSuffix(suffix) }.count
        }
        let stop = Mutex<(@Sendable () -> Void)?>(nil), stopped = Mutex(false)
        let task = Task { try await Self.export(request, to: out) { p in
            let now = switch stage {
            case "opening": p.phase == .preparing
            case "writing": p.phase == .preparing && files(".vxsf") > 0
            case "masking": p.phase == .preparing && files(".vxpm") > 0
            default: p.phase == .encoding
            }
            guard now, stopped.withLock({ s in defer { s = true }; return !s }) else { return }
            stop.withLock { $0 }?()
        } }
        stop.withLock { $0 = { task.cancel() } }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(stopped.withLock { $0 }, "stopped while \(stage)")
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(await Self.ended(Self.started(in: data.folder)), "no helper is left running")
    }

    /// A small disk image of its own, mounted in a fresh folder; `detach` unmounts it.
    static func smallDisk(_ name: String) throws -> (mount: URL, detach: @Sendable () -> Void) {
        let folder = ScenesFixture.temporary(name)
        let image = folder.appendingPathComponent("small.dmg"), mount = folder.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try Self.hdiutil("create", "-size", "24m", "-fs", "HFS+", "-volname", "VoxClipTestFull", "-quiet", image.path)
        try Self.hdiutil("attach", "-nobrowse", "-noautoopen", "-quiet", "-mountpoint", mount.path, image.path)
        return (mount, { try? Self.hdiutil("detach", "-force", "-quiet", mount.path) })
    }

    /// Takes all but `leaving` bytes of the disk at `mount`.
    static func fill(_ mount: URL, leaving: Int) throws {
        let free = try #require(try mount.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity)
        try Data(count: max(0, free - leaving)).write(to: mount.appendingPathComponent("filler"))
    }

    /// A full disk while the graphics and the masks are written (the review's missing tests): a small disk image of its
    /// own holds the data folder, nearly full. The export stops and names the cache's folder on that disk, not the
    /// export's (package 6c), writes no file, leaves no helper and no half-written chunk or mask.
    @Test func aFullDiskStopsTheExportAndSaysSo() async throws {
        let (mount, detach) = try Self.smallDisk("disk")
        defer { detach() }
        let data = mount.appendingPathComponent("data", isDirectory: true)
        let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
        try assets.allow(try assets.store(ScenesFixture.page("good")))
        let request = try await SceneCompositeTests.request(data: ["run": "full-disk"], dataFolder: data)
        // All but 256 KB taken: the first chunk doesn't fit.
        try Self.fill(mount, leaving: 256 * 1024)
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        do {
            try await Self.export(request, to: out)
            Issue.record("the export finished on a full disk")
        } catch let error as VoxClipError {
            let said = "\(error)"
            print("full disk: \(said)")
            if case .diskFull(let folder, _) = error {
                #expect(URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
                        == data.appendingPathComponent("Cache", isDirectory: true).resolvingSymlinksInPath().path, "\(said)")
            } else { Issue.record("not a full disk: \(said)") }
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(await Self.ended(Self.started(in: data)), "no helper is left running")
        let left = (FileManager.default.enumerator(atPath: data.appendingPathComponent("Cache").path)?.allObjects as? [String]) ?? []
        #expect(!left.contains { $0.hasSuffix(".tmp") }, "\(left)")
    }

    /// A full disk while a mask file is written (package 6c): the store says the disk is full and names its folder, never
    /// a storage fault in other words, and leaves no temporary file.
    @Test func aFullDiskWhileAMaskIsWrittenNamesItsFolder() throws {
        let (mount, detach) = try Self.smallDisk("mask-disk")
        defer { detach() }
        let list = PictureList(starts: [.zero], ends: [CMTime(value: 1, timescale: 30)], edits: [0])
        let store = try MaskStore.shared(folder: mount.appendingPathComponent("masks", isDirectory: true), contentKey: "full",
                                         method: "test", width: 32, height: 32, list: list, register: false)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Self.fill(mount, leaving: 64 * 1024)
        let made = MaskFile.Made(hasPerson: true, coverage: 0.5, payload: Data(repeating: 1, count: 512 * 1024))
        let result = MaskQueue.lanes[0].sync { Result { try store.write(0, [made]) } }
        guard case .failure(let error) = result else { Issue.record("a mask file was written on a full disk"); return }
        #expect(error as? VoxClipError == .diskFull(store.directory.path), "\(error)")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        #expect(left.isEmpty, "\(left)")
    }

    /// What the test below shares with the export's hook and a detached task (a class: Xcode 26 refuses a local Mutex there).
    private final class CoverStop: Sendable {
        let state = Mutex((atCover: false, held: false, done: false))
        let pass = Mutex<Task<Void, Never>?>(nil)
    }

    /// Stop while the cover waits for its mask behind someone else's long mask pass (second review, F): after the export
    /// made its masks and just before its cover, they are lost and another pass over the whole recording holds the masks'
    /// queue (here: until the test lets it go). The export ends within 2 s of Stop.
    @Test func stopWhileTheCoverWaitsForItsMask() async throws {
        let data = try Self.data()
        var request = try await SceneCompositeTests.request(layers: [.behind, .front], data: ["run": "cover-stop"], dataFolder: data.folder)
        let key = String(repeating: "4", count: 64)
        request.sourceContentKey = key
        let cache = data.folder.appendingPathComponent("Cache", isDirectory: true)
        let folder = try #require(PersonMasks.cacheFolder(contentKey: key, cache: cache, create: true))
        let masks = try await SceneFrames.masks(recording: request.sourceURL, contentKey: key, folder: folder)
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        let gate = DispatchSemaphore(value: 0)
        let cover = CoverStop()
        AVExporter.beforeCover.withLock { $0 = { render in
            guard render.sourceContentKey == key else { return }
            try? await masks.removeAll()
            let pass = Task.detached {
                _ = try? await masks.prepare([CMTimeRange(start: .zero, duration: CMTime(value: 3, timescale: 1))]) { _ in
                    guard cover.state.withLock({ s in defer { s.held = true }; return !s.held }) else { return }
                    gate.wait()
                }
            }
            cover.pass.withLock { $0 = pass }
            while !cover.state.withLock({ $0.held }) { try? await Task.sleep(for: .milliseconds(10)) }
            cover.state.withLock { $0.atCover = true }
        } }
        defer { AVExporter.beforeCover.withLock { $0 = nil } }
        let job = ExportJob(render: request, outputURL: out, cover: ExportCover(seconds: 2.2))
        let task = Task { _ = try await AVExporter(appVersion: "0.1.0").export(job) { _ in } }
        let end = Date().addingTimeInterval(600)
        while !cover.state.withLock({ $0.atCover }), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        try #require(cover.state.withLock { $0.atCover })
        try await Task.sleep(for: .milliseconds(500))
        let stopped = ContinuousClock.now
        task.cancel()
        let waiter = Task { _ = await task.result; cover.state.withLock { $0.done = true } }
        while !cover.state.withLock({ $0.done }), ContinuousClock.now - stopped < .seconds(5) { try await Task.sleep(for: .milliseconds(20)) }
        let took = ContinuousClock.now - stopped
        gate.signal()
        let result = await task.result
        _ = await waiter.value
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(took < .seconds(2), "the export ended \(took) after Stop")
        #expect(!FileManager.default.fileExists(atPath: out.path))
        await cover.pass.withLock { $0 }?.value
        #expect(await Self.ended(Self.started(in: data.folder)), "no helper is left running")
    }

    static func hdiutil(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw VoxClipError.exportFailed("hdiutil \(arguments.first ?? "") ended with \(process.terminationStatus)") }
    }
}

/// A TCP and UDP listener on 127.0.0.1 for the hostile page: logs every connection and packet.
final class ExportCanary: Sendable {
    let tcpPort: UInt16, udpPort: UInt16
    private let tcp: Int32, udp: Int32
    private let log = Mutex<[String]>([])
    var hits: [String] { log.withLock { $0 } }

    init() {
        func bind(_ type: Int32) -> (Int32, UInt16) {
            let fd = socket(AF_INET, type, 0)
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = 0; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
            return (fd, UInt16(bigEndian: a.sin_port))
        }
        (tcp, tcpPort) = bind(SOCK_STREAM); listen(tcp, 64)
        (udp, udpPort) = bind(SOCK_DGRAM)
        let t = tcp, u = udp
        Thread.detachNewThread { [self] in
            while true { let c = accept(t, nil, nil); if c < 0 { return }; log.withLock { $0.append("tcp connect") }; close(c) }
        }
        Thread.detachNewThread { [self] in
            var buf = [UInt8](repeating: 0, count: 2048)
            while true { let n = recv(u, &buf, buf.count, 0); if n < 0 { return }; log.withLock { $0.append("udp \(n) bytes") } }
        }
    }
    deinit { close(tcp); close(udp) }
}
#endif
