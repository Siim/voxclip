@preconcurrency import AVFoundation
import Foundation
import PersonMaskTestSupport
import QuartzCore
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// Scene plan 4b, Prove: playback of a 30 s scene with two layers at 1080x1920 drops no frames the clip without it
/// doesn't drop; memory while playing and exporting; drawing time and the size on disk; each with the load. A
/// measurement, not a check that runs everywhere: set VOXCLIP_SCENE_MEASURE=1. The recording is made from an approved
/// generated photo; the page is `graphics` (behind and front).
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages && ProcessInfo.processInfo.environment["VOXCLIP_SCENE_MEASURE"] == "1"),
       .timeLimit(.minutes(120)))
struct ScenePlaybackMeasureTests {
    static let seconds = 30.0, frameCount = 900

    static func footprintMB() -> Double { Double(ProcStats.footprint(getpid()) ?? 0) / 1_048_576 }

    /// Samples this process's footprint every 100 ms while `work` runs: its peak above the footprint before, in MB.
    static func peak<T>(_ work: () async throws -> T) async rethrows -> (T, Double) {
        let base = footprintMB(), top = Mutex(base)
        let sampler = Task { while !Task.isCancelled { let now = footprintMB(); top.withLock { $0 = max($0, now) }; try? await Task.sleep(for: .milliseconds(100)) } }
        defer { sampler.cancel() }
        let value = try await work()
        return (value, top.withLock { $0 } - base)
    }

    /// Plays `graph` at 1x from the start for its length through a video output polled at 240 Hz, as a screen would
    /// pull it: the frames that came in time and the frames that never showed.
    @MainActor static func play(_ graph: RenderGraph, seconds: Double = ScenePlaybackMeasureTests.seconds) async throws -> (shown: Int, missed: Int, footprint: Double) {
        let item = AVPlayerItem(asset: graph.composition)
        item.videoComposition = graph.videoComposition
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        let ready = Date().addingTimeInterval(30)
        while item.status != .readyToPlay, Date() < ready { try await Task.sleep(for: .milliseconds(20)) }
        try #require(item.status == .readyToPlay)
        await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        let base = footprintMB(), top = Mutex(base)
        let sampler = Task.detached { while !Task.isCancelled { let now = footprintMB(); top.withLock { $0 = max($0, now) }; try? await Task.sleep(for: .milliseconds(100)) } }
        defer { sampler.cancel() }
        var seen = Set<Int>()
        player.play()
        let end = Date().addingTimeInterval(seconds + 0.5)
        while Date() < end {
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            var shownAt = CMTime.invalid
            if output.hasNewPixelBuffer(forItemTime: time), output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shownAt) != nil {
                seen.insert(Int((shownAt.seconds * 30).rounded()))
            }
            try? await Task.sleep(for: .microseconds(4_166))
        }
        player.pause()
        let last = seen.max() ?? 0
        return (seen.count, (0...last).count - seen.count, top.withLock { $0 } - base)
    }

    /// Every frame of `graph`'s composition through the compositor as fast as it goes, without copying them.
    static func readAll(_ graph: RenderGraph) async throws -> (frames: Int, seconds: Double) {
        guard let composition = graph.composition.copy() as? AVComposition else { throw CocoaError(.fileReadUnknown) }
        let videoComposition = graph.videoComposition
        return try await MediaReadQueue.run {
            let reader = try AVAssetReader(asset: composition)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: composition.tracks(withMediaType: .video),
                                                             videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            output.videoComposition = videoComposition
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            let started = Date()
            var count = 0
            while MediaReadQueue.copyNext(output) != nil { count += 1 }
            return (count, Date().timeIntervalSince(started))
        }
    }

    /// Where a preview frame's time goes with a drawn scene of two layers at 1080x1920: the compositor's whole frame with
    /// and without it, and apart from that the cache's two layers and the person mask (a 4 s clip of `graphics`).
    @Test func whereAFrameGoes() async throws {
        let folder = ScenesFixture.temporary("profile")
        let photo = ScenesFixture.shared.appendingPathComponent("fixtures/person-mask/long-hair.jpg")
        let video = folder.appendingPathComponent("person.mov")
        try await TestVideo.write(TestScene.single(try await TestScene.cutout(photo: photo), size: CGSize(width: 1080, height: 1920)),
                                  options: TestVideo.Options(duration: 4), to: video)
        let data = folder.appendingPathComponent("data", isDirectory: true)
        let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
        let digest = try assets.store(ScenesFixture.page("graphics"))
        try assets.allow(digest)
        let beats = [SceneBeatTime(id: "quiet", start: 0, end: 4)]
        let total = Int64(4 * 48_000)
        var request = RenderRequest(sourceURL: video, plan: EditPlan(sampleRate: 48_000, totalSamples: total, kept: [MediaInterval(startSample: 0, endSample: total)]),
                                    output: OutputSpec(size: PixelSize(width: 1080, height: 1920), fps: 30, videoBitrate: 8_000_000))
        request.sourceContentKey = String(repeating: "6", count: 64)
        var plain = request
        request.scene = try SceneRenderInput(sceneId: "profile", asset: digest, folder: SceneRenderInput.folder(asset: digest, dataRoot: data),
                                             cache: data.appendingPathComponent("Cache", isDirectory: true), layers: [.behind, .front], shape: .portrait,
                                             beats: beats, groups: [SceneGroup(frames: 0..<120, beats: beats, data: ScenesFixture.data("graphics"))],
                                             fps: 30, frameCount: 120, width: 1080, height: 1920, captions: .shown)
        try await #require(try await CompositionBuilder().build(request).scene).prepare()
        request.forPreview = true
        plain.forPreview = true
        print("profile: prepared; reading (pid \(getpid()))")
        for round in 1...3 {
            for (name, r) in [("without", plain), ("with", request)] {
                let (count, seconds) = try await Self.readAll(try await CompositionBuilder().build(r))
                print(String(format: "profile %@ the scene, round %d: %d frames in %.2f s, %.1f ms a frame (load %@)",
                             name, round, count, seconds, seconds * 1000 / Double(max(1, count)), SceneDrawTests.load()))
            }
        }
        for (name, r) in [("without", plain), ("with", request)] {
            let played = try await Self.play(try await CompositionBuilder().build(r), seconds: 4)
            print(String(format: "profile playback %@ the scene: %d frames shown, %d missed (load %@)", name, played.shown, played.missed, SceneDrawTests.load()))
        }
        let scene = try #require(try await CompositionBuilder().build(request).scene)
        let size = CGSize(width: 1080, height: 1920)
        var layers: [Double] = [], person: [Double] = []
        for n in 0..<120 {
            let started = Date()
            _ = scene.image(.behind, frame: n, output: size)
            _ = scene.image(.front, frame: n, output: size)
            layers.append(Date().timeIntervalSince(started) * 1000)
            let asked = Date()
            _ = try scene.person(atEdited: Double(n) / 30)
            person.append(Date().timeIntervalSince(asked) * 1000)
        }
        func p90(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count * 9 / 10] }
        print(String(format: "profile parts: both layers from the cache %.1f ms median, %.1f ms p90; the person mask %.1f ms median, %.1f ms p90 (load %@)",
                     median(layers), p90(layers), median(person), p90(person), SceneDrawTests.load()))
    }

    @Test func aThirtySecondSceneWithTwoLayers() async throws {
        let folder = ScenesFixture.temporary("measure")
        let photo = ScenesFixture.shared.appendingPathComponent("fixtures/person-mask/long-hair.jpg")
        let video = folder.appendingPathComponent("person.mov")
        try await TestVideo.write(TestScene.single(try await TestScene.cutout(photo: photo), size: CGSize(width: 1080, height: 1920)),
                                  options: TestVideo.Options(duration: Self.seconds), to: video)
        let data = folder.appendingPathComponent("data", isDirectory: true)
        let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
        let digest = try assets.store(ScenesFixture.page("graphics"))
        try assets.allow(digest)
        let page = try JSONSerialization.jsonObject(with: ScenesFixture.data("graphics")) as! [String: Any]
        let beats = (page["beats"] as! [[String: Any]]).map { SceneBeatTime(id: $0["id"] as! String, start: $0["start"] as! Double, end: $0["end"] as! Double) }
        let last = Int((beats.map(\.end).max()! * 30).rounded(.up))
        let total = Int64(Self.seconds * 48_000)
        var request = RenderRequest(sourceURL: video, plan: EditPlan(sampleRate: 48_000, totalSamples: total, kept: [MediaInterval(startSample: 0, endSample: total)]),
                                    output: OutputSpec(size: PixelSize(width: 1080, height: 1920), fps: 30, videoBitrate: 8_000_000))
        request.sourceContentKey = String(repeating: "7", count: 64)
        var plain = request
        request.scene = try SceneRenderInput(sceneId: "measure", asset: digest, folder: SceneRenderInput.folder(asset: digest, dataRoot: data),
                                         cache: data.appendingPathComponent("Cache", isDirectory: true), layers: [.behind, .front], shape: .portrait,
                                         beats: beats, groups: [SceneGroup(frames: 0..<last, beats: beats, data: ScenesFixture.data("graphics"))],
                                         fps: 30, frameCount: Self.frameCount, width: 1080, height: 1920, captions: .shown)

        // Drawing: every frame of the beats and every mask, as an export does first.
        let graph = try await CompositionBuilder().build(request)
        let scene = try #require(graph.scene)
        // The graphics are the first half of the progress and the masks the second; the helper's own footprint too.
        let started = Date(), graphicsDone = Mutex<Date?>(nil), helperPeak = Mutex(0.0)
        // The helpers' numbers are known in test builds only (DEBUG); a release build reports 0 for them.
        #if DEBUG
        let before = SceneDrawQueue.everyStarted.withLock { $0.count }
        let helperSampler = Task.detached {
            while !Task.isCancelled {
                let pids = SceneDrawQueue.everyStarted.withLock { Array($0.dropFirst(before)) }
                let sum = pids.compactMap { ProcStats.footprint($0) }.reduce(0, +)
                helperPeak.withLock { $0 = max($0, Double(sum) / 1_048_576) }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        #else
        let helperSampler = Task {}
        #endif
        let (stats, drawPeak) = try await Self.peak { try await scene.prepare { p in if p >= 0.5 { graphicsDone.withLock { $0 = $0 ?? Date() } } } }
        helperSampler.cancel()
        let graphicsSeconds = (graphicsDone.withLock { $0 } ?? Date()).timeIntervalSince(started)
        let drawn = SceneFrameStore.size(scene.store.folder(scene.keys[0].value))
        let masks = SceneFrameStore.size(data.appendingPathComponent("Cache/\(request.sourceContentKey!)"))
        print(String(format: "preparing %d frames x 2 layers at 1080x1920: %.1f s, the graphics %.1f s (%.0f ms a frame) and the masks %.1f s; %.1f MB drawn and %.1f MB of masks on disk; this process +%.0f MB, the helper up to %.0f MB (load %@)",
                     last, stats.seconds, graphicsSeconds, graphicsSeconds * 1000 / Double(last), stats.seconds - graphicsSeconds,
                     Double(drawn) / 1e6, Double(masks) / 1e6, drawPeak, helperPeak.withLock { $0 }, SceneDrawTests.load()))

        // Playback, the preview's composition, with the scene drawn and without it, twice each, alternating.
        request.forPreview = true
        plain.forPreview = true
        for round in 1...2 {
            for (name, r) in [("without", plain), ("with", request)] {
                let preview = try await CompositionBuilder().build(r)
                let load = SceneDrawTests.load()
                let played = try await Self.play(preview)
                print(String(format: "playback %@ the scene, round %d: %d frames shown, %d missed, this process +%.0f MB (load before %@, after %@)",
                             name, round, played.shown, played.missed, played.footprint, load, SceneDrawTests.load()))
            }
        }

        // Exporting, with and without the scene.
        for (name, r) in [("without", plain), ("with", request)] {
            var job = r
            job.forPreview = false
            let out = folder.appendingPathComponent("export-\(name).mp4")
            let started = Date()
            let (_, top) = try await Self.peak { try await AVExporter(appVersion: "0.1.0").export(ExportJob(render: job, outputURL: out)) { _ in } }
            print(String(format: "export %@ the scene: %.1f s, this process +%.0f MB (load %@)", name, Date().timeIntervalSince(started), top, SceneDrawTests.load()))
        }
    }
}
