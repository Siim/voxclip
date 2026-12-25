import AVFoundation
import CoreVideo
import Foundation
import QuartzCore
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia

/// The preview draws real frames (design.md §5.4.4 g): at the clip's speed, with cuts and with captions, read through the
/// player's own video output; a caption that can't be drawn leaves the picture and says why, while an export still fails.
@Suite(.serialized, .offlineFixtures) struct PreviewFramesTests {
    static func request(_ source: URL, speed: Double?, cuts: Bool) -> RenderRequest {
        let kept = cuts ? [MediaInterval(startSample: 0, endSample: 30_000), MediaInterval(startSample: 40_000, endSample: 70_000),
                           MediaInterval(startSample: 80_000, endSample: 96_000)]
                        : [MediaInterval(startSample: 0, endSample: 96_000)]
        let plan = EditPlan(sampleRate: 48000, totalSamples: 96000, kept: kept)
        var request = RenderRequest(sourceURL: source, plan: plan, output: OutputSpec(size: PixelSize(width: 320, height: 180), fps: 30, videoBitrate: 1_000_000))
        if let speed { request.clipControls = ProjectClipControls(clipId: "c", speed: speed) }
        return request
    }

    /// A caption layout over the whole edited take, in vox-bold at the output's size.
    static func captioned(_ request: RenderRequest) async throws -> RenderRequest {
        let shared = try CaptionMediaFixtures.shared()
        let pipeline = try CaptionPipeline(shared: shared)
        let words = [CaptionWord(id: "w1", text: "First", start: 0, end: 0.6), CaptionWord(id: "w2", text: "sale", start: 0.6, end: 1.2),
                     CaptionWord(id: "w3", text: "scammer", start: 1.2, end: 1.9)]
        let layout = try await pipeline.layout(words: words, language: "en", style: CaptionMediaFixtures.style("vox-bold", shared: shared),
            position: .init(x: 0.5, y: 0.8), frame: request.output.size, duration: request.timeline.duration)
        var result = request
        result.captionLayout = layout
        result.captions = layout.track
        return result
    }

    /// The mean of the frame's colour channels (0–255) at `seconds` of edited time, while playing; -1 with no frame.
    @MainActor static func meanLuma(_ controller: PreviewPlayerController, at seconds: Double) async throws -> Double {
        let item = try #require(controller.player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        defer { item.remove(output) }
        for _ in 0..<100 where item.status != .readyToPlay && item.status != .failed { try await Task.sleep(for: .milliseconds(50)) }
        try await controller.seek(to: seconds, exact: true)
        controller.play()
        var buffer: CVPixelBuffer?
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(50))
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            if output.hasNewPixelBuffer(forItemTime: time), let copied = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                buffer = copied; break
            }
        }
        controller.pause()
        guard let buffer else { return -1 }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        var sum = 0.0
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                let pixel = base + y * row + x * 4
                sum += Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])
            }
        }
        let samples = Double((height / 4) * (width / 4) * 3)
        return sum / samples
    }

    /// The controller's failure events, collected as they arrive.
    @MainActor final class Failures {
        private(set) var events: [(VoxClipError, PreviewFailureReason?)] = []
        private var task: Task<Void, Never>?
        init(_ controller: PreviewPlayerController) {
            task = Task { @MainActor [weak self] in
                for await event in controller.events {
                    if case .failed(let error, let reason) = event { self?.events.append((error, reason)) }
                }
            }
        }
        func stop() { task?.cancel() }
    }

    /// Forces the caption layout's draw to fail in every frame.
    static let failingDraw: CaptionLayoutDraw = { _, _, _, _, _ in throw CaptionFailure.invalid("Synthetic caption failure") }

    private actor FailingRasterizer: CaptionRasterizer {
        func rasterize(_ request: CaptionRasterRequest) async throws -> CaptionRaster {
            throw VoxClipError.decodeFailed("Synthetic caption raster failure")
        }
    }

    @MainActor @Test(.timeLimit(.minutes(2)), arguments: [(nil as Double?, false), (nil, true), (1.1, false), (1.1, true), (1.25, true)])
    func previewShowsFrames(speed: Double?, cuts: Bool) async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        try await controller.load(Self.request(source, speed: speed, cuts: cuts))
        let luma = try await Self.meanLuma(controller, at: 0.5)
        #expect(luma > 20, "speed=\(String(describing: speed)) cuts=\(cuts) luma=\(luma)")
    }

    /// Playing on from these jumps often kept the picture frozen until the clip's end (3 of 12 here, 7 of 24 in the test above).
    @MainActor @Test(.timeLimit(.minutes(2)), arguments: [(1.1, 0.5), (0.9, 1.0), (1.3, 1.0)])
    func thePictureMovesOnAfterAJump(speed: Double, at seconds: Double) async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        try await controller.load(Self.request(source, speed: speed, cuts: false))
        for jump in 1...4 {
            try await controller.seek(to: 0.2 * Double(jump), exact: true)
            let luma = try await Self.meanLuma(controller, at: seconds)
            #expect(luma > 20, "jump \(jump) to \(seconds) s at \(speed)x: \(luma)")
        }
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func aSeekIntoARestoredCutLandsAtTheClickedTimeAfterTheUpdate() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        let cut = Self.request(source, speed: nil, cuts: true)
        let restored = Self.request(source, speed: nil, cuts: false)
        try await controller.load(cut)

        try await controller.seek(to: 0.75, on: restored.timeline, exact: true)
        #expect(abs(controller.player.currentTime().seconds - 0.625) < 0.001)

        try await controller.update(restored)
        #expect(abs(controller.player.currentTime().seconds - 0.75) < 0.001)
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func aRecordingHoldDiscardsTheRetainedSeekButCarriesThePlayhead() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        let cut = Self.request(source, speed: nil, cuts: true)
        let restored = Self.request(source, speed: nil, cuts: false)
        try await controller.load(cut)
        try await controller.seek(to: 0.75, on: restored.timeline, exact: true)

        controller.pause()
        controller.cancelPendingSeek()
        try await controller.update(restored)

        let nextKeptSourceTime = 40_000.0 / 48_000
        let carriedTime = controller.player.currentTime().seconds
        #expect(abs(carriedTime - nextKeptSourceTime) < 0.001, "Carried \(carriedTime) from the cut seam")
    }

    #if DEBUG
    @MainActor @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func aRecordingHoldCancelsAReplacementSeekOnlyForAnExplicitTarget(mappedSeek: Bool) async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        let cut = Self.request(source, speed: nil, cuts: true)
        let restored = Self.request(source, speed: nil, cuts: false)
        try await controller.load(cut)
        let seekClock = mappedSeek ? restored.timeline : cut.timeline
        try await controller.seek(to: 0.75, on: seekClock, exact: true)

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        controller.seekPlayerForTest = { _, _, _ in
            started.continuation.finish()
            for await _ in release.stream {}
            #expect(Task.isCancelled == mappedSeek)
            return true
        }
        let update = Task { try await controller.update(restored) }
        defer { release.continuation.finish(); update.cancel() }
        for await _ in started.stream {}
        controller.pause()
        controller.cancelPendingSeek()
        release.continuation.finish()
        try await update.value
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func aSupersededUpdateDoesNotResumePlaybackWhileItsReplacementBuilds() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        let old = Self.request(source, speed: nil, cuts: false)
        let first = Self.request(source, speed: 1.25, cuts: true)
        let next = Self.request(source, speed: 1.5, cuts: false)
        try await controller.load(old)

        let seekStarted = AsyncStream<Void>.makeStream()
        let finishSeek = AsyncStream<Void>.makeStream()
        controller.seekPlayerForTest = { player, _, _ in
            player.pause()
            seekStarted.continuation.finish()
            for await _ in finishSeek.stream {}
            return true
        }
        let buildStarted = AsyncStream<Void>.makeStream()
        let finishBuild = AsyncStream<Void>.makeStream()
        controller.beforeBuildForTest = { request in
            guard request.timeline == next.timeline else { return }
            buildStarted.continuation.finish()
            for await _ in finishBuild.stream {}
        }
        controller.play()
        try #require(controller.player.rate != 0)
        let firstUpdate = Task { try await controller.update(first) }
        defer { finishSeek.continuation.finish(); firstUpdate.cancel() }
        for await _ in seekStarted.stream {}
        let firstItem = controller.player.currentItem
        let nextUpdate = Task { try await controller.update(next) }
        defer { finishBuild.continuation.finish(); nextUpdate.cancel() }
        for await _ in buildStarted.stream {}
        finishSeek.continuation.finish()
        try await firstUpdate.value

        #expect(controller.player.currentItem === firstItem)
        #expect(controller.player.rate == 0)
        finishBuild.continuation.finish()
        try await nextUpdate.value
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func aSeekInterruptedByAnItemSwapCompletesAtTheReplacementPosition() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        let old = Self.request(source, speed: nil, cuts: false)
        let next = Self.request(source, speed: 1.25, cuts: false)
        try await controller.load(old)

        let started = AsyncStream<Void>.makeStream()
        let swapped = AsyncStream<Void>.makeStream()
        var holdFirst = true
        controller.seekPlayerForTest = { player, time, tolerance in
            guard holdFirst else {
                return await player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
            }
            holdFirst = false
            started.continuation.finish()
            for await _ in swapped.stream {}
            return false
        }
        let seek = Task { try await controller.seek(to: 0.75, on: old.timeline, exact: true) }
        defer { swapped.continuation.finish(); seek.cancel() }
        for await _ in started.stream {}
        let firstItem = controller.player.currentItem
        try await controller.update(next)
        #expect(controller.player.currentItem !== firstItem)
        swapped.continuation.finish()
        try await seek.value
        #expect(abs(controller.player.currentTime().seconds - 0.6) < 0.001)
    }
    #endif

    @MainActor @Test(.timeLimit(.minutes(2)))
    func aMappedSeekUsesTheInstalledSpeedAndCarriesAcrossTheUpdate() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        defer { controller.close() }
        let old = Self.request(source, speed: 1.25, cuts: false)
        let next = Self.request(source, speed: 1.1, cuts: true)
        try await controller.load(old)

        let target = 0.9
        let installed = try #require(controller.installedTimeline)
        let onOldClock = next.timeline.seekTime(target, on: installed)
        #expect(onOldClock > target)
        try await controller.seek(to: onOldClock, exact: true)
        let oldTimestamp = old.speedTiming.rendered(onOldClock)
        #expect(abs(controller.player.currentTime().seconds - oldTimestamp) < 0.001)

        try await controller.update(next)
        #expect(controller.installedTimeline == next.timeline)
        #expect(abs(controller.editedTime - target) < 0.001)
        let newTimestamp = next.speedTiming.rendered(target)
        #expect(abs(controller.player.currentTime().seconds - newTimestamp) < 0.001)
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func captionedPreviewAtClipSpeedShowsFrames() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController()
        let failures = Failures(controller)
        defer { controller.close(); failures.stop() }
        let request = try await Self.captioned(Self.request(source, speed: 1.1, cuts: true))
        try await controller.load(request)
        for time in [0.3, 0.9, 1.5] {
            let luma = try await Self.meanLuma(controller, at: time)
            #expect(luma > 20, "t=\(time) luma=\(luma)")
        }
        #expect(failures.events.isEmpty)
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func aProcessedPreviewShowsPictureWhenTheAudioStartsFirst() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let root = try LipsyncImportFixture.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let processedSource = try await Self.delayedVideo(source, by: CMTime(value: 1, timescale: 2), in: root)
        let controller = PreviewPlayerController()
        let layer = AVPlayerLayer(player: controller.player)
        let failures = Failures(controller)
        defer { controller.close(); failures.stop() }
        try await controller.load(Self.request(source, speed: nil, cuts: false))
        try #require(await Self.waitForPicture(layer))
        try await controller.update(Self.captioned(Self.request(processedSource, speed: 1.1, cuts: false)))
        let pictureReady = await Self.waitForPicture(layer)
        #expect(layer.player?.currentItem?.status == .readyToPlay)
        #expect(pictureReady, "preview: display stalled, layer reattached")
        #expect(failures.events.isEmpty, "preview: compositor reason=\(failures.events.map { $0.1?.rawValue })")
    }

    @MainActor static func waitForPicture(_ layer: AVPlayerLayer) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        while !layer.isReadyForDisplay, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(30))
        }
        return layer.isReadyForDisplay
    }

    static func delayedVideo(_ source: URL, by delay: CMTime, in directory: URL) async throws -> URL {
        let asset = AVURLAsset(url: source)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let duration = try await asset.load(.duration)
        let composition = AVMutableComposition()
        let picture = try #require(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let sound = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try picture.insertTimeRange(.init(start: .zero, duration: duration - delay), of: video, at: delay)
        try sound.insertTimeRange(.init(start: .zero, duration: duration), of: audio, at: .zero)
        let url = directory.appendingPathComponent("delayed-picture.mov")
        let exporter = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: url, as: .mov)
        let stored = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let firstEdit = try #require(try await stored.load(.segments).first)
        try #require(firstEdit.isEmpty && firstEdit.timeMapping.target.duration == delay)
        return url
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func captionLayoutFailureInPreviewKeepsThePictureAndSaysWhy() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let controller = PreviewPlayerController(builder: CompositionBuilder(captionDrawHook: Self.failingDraw))
        let failures = Failures(controller)
        defer { controller.close(); failures.stop() }
        try await controller.load(Self.captioned(Self.request(source, speed: 1.1, cuts: false)))
        let first = try await Self.meanLuma(controller, at: 0.4)
        let second = try await Self.meanLuma(controller, at: 1.2)
        #expect(first > 20 && second > 20, "luma \(first), \(second)")
        for _ in 0..<40 where failures.events.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        // Once per loaded item, however many frames failed.
        #expect(failures.events.count == 1)
        #expect(failures.events.first?.1 == .captionLayout)
    }

    @MainActor @Test(.timeLimit(.minutes(2)))
    func captionRasterFailureInPreviewKeepsThePictureAndSaysWhy() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let shared = try FixtureLoader.sharedRoot(environment: [:])
        let style = try JSONDecoder().decode(CaptionStyle.self, from: Data(contentsOf: shared.appendingPathComponent("caption-styles/styles/vox-highlight.json")))
        let page = CaptionPage(index: 0, words: [CaptionWord(id: "word", text: "test", start: 0, end: 2)], start: 0, end: 2,
            fontPx: 20, block: CaptionRect(x: 0, y: 0, width: 40, height: 20), visual: CaptionRect(x: 0, y: 0, width: 40, height: 20))
        var request = Self.request(source, speed: nil, cuts: false)
        request.captions = CaptionTrack(pages: [page]); request.style = style
        let controller = PreviewPlayerController(builder: CompositionBuilder(rasterizer: FailingRasterizer()))
        let failures = Failures(controller)
        defer { controller.close(); failures.stop() }
        try await controller.load(request)
        let luma = try await Self.meanLuma(controller, at: 0.6)
        #expect(luma > 20, "luma \(luma)")
        for _ in 0..<40 where failures.events.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(failures.events.count == 1)
        #expect(failures.events.first?.1 == .captionRaster)
    }

    @Test(.timeLimit(.minutes(2)))
    func captionLayoutFailureStillFailsTheExport() async throws {
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let request = try await Self.captioned(Self.request(source, speed: 1.1, cuts: false))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-preview-frames-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let exporter = AVExporter(builder: CompositionBuilder(captionDrawHook: Self.failingDraw))
        await #expect(throws: (any Error).self) {
            try await exporter.export(ExportJob(render: request, outputURL: directory.appendingPathComponent("failed.mp4"))) { _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
