import Foundation
import AVFoundation
import CoreImage
import VideoToolbox
import Darwin
import ImageIO
import os
import Synchronization
import UniformTypeIdentifiers
import VoxClipCore

private struct ExportPumpSource: @unchecked Sendable {
    let samples: ExportSampleReader
    let receiver: AVAssetWriterInput.SampleBufferReceiver
}

// Test seam at the composed writer input. No pixel buffer or sample buffer escapes the callback.
struct WriterBoundarySample: Sendable {
    let frame: Int64
    let pts: Double
    let rgb: [[Int]]
}

struct WriterBoundaryObservation: Sendable {
    let frames: Set<Int64>
    let points: [(x: Int, y: Int)]
    let receive: @Sendable (WriterBoundarySample) -> Void

    func capture(_ sample: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, frame: Int64) throws -> WriterBoundarySample {
        try sample.withUnsafeSampleBuffer { raw in
            guard let buffer = CMSampleBufferGetImageBuffer(raw),
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
                throw VoxClipError.decodeFailed("Observed writer input is not BGRA")
            }
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            guard points.allSatisfy({ $0.x >= 0 && $0.x < width && $0.y >= 0 && $0.y < height }) else {
                throw VoxClipError.decodeFailed("Writer observation point is outside the frame")
            }
            let status = CVPixelBufferLockBaseAddress(buffer, .readOnly)
            guard status == kCVReturnSuccess else { throw VoxClipError.decodeFailed("Cannot lock writer input") }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
                throw VoxClipError.decodeFailed("Writer input has no base address")
            }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let rgb = points.map { point in
                let offset = point.y * stride + point.x * 4
                return [Int(base[offset + 2]), Int(base[offset + 1]), Int(base[offset])]
            }
            return WriterBoundarySample(frame: frame, pts: sample.presentationTimeStamp.seconds, rgb: rgb)
        }
    }
}

/// Native export implementation; architecture §5.6.
public actor AVExporter: Exporter {
    private let builder: CompositionBuilder
    private var busy = false
    private var waiting: [(UUID, CheckedContinuation<Void, any Error>)] = []
    private var activeID: UUID?
    private var activePumps: ExportPumpState?
    private let appendCheck: (@Sendable (Int, Int64) throws -> Void)?
    private let pumpObserver: (@Sendable (ExportPumpEvent) -> Void)?
    private let pullCheck: (@Sendable (Int) -> Void)?
    private let decodeCheck: (@Sendable (Int) -> Void)?
    private let writerObservation: WriterBoundaryObservation?
    private let appVersion: String?
    private let capacityProvider: DiskCapacity.Provider
    private var cleanupRegistry: URL?
    public init(appVersion: String? = nil, cleanupRegistry: URL? = nil) { builder = CompositionBuilder(); appendCheck = nil; pumpObserver = nil; pullCheck = nil; decodeCheck = nil; writerObservation = nil; self.appVersion = appVersion; capacityProvider = DiskCapacity.systemVolume; self.cleanupRegistry = cleanupRegistry }
    public init(rasterizer: any CaptionRasterizer, appVersion: String? = nil) { builder = CompositionBuilder(rasterizer: rasterizer); appendCheck = nil; pumpObserver = nil; pullCheck = nil; decodeCheck = nil; writerObservation = nil; self.appVersion = appVersion; capacityProvider = DiskCapacity.systemVolume }
    /// Tests: an exporter whose compositions come from `builder` (a forced caption failure).
    init(builder: CompositionBuilder) {
        self.builder = builder; appendCheck = nil; pumpObserver = nil; pullCheck = nil; decodeCheck = nil; writerObservation = nil
        appVersion = nil; capacityProvider = DiskCapacity.systemVolume
    }
    init(capacityProvider: @escaping DiskCapacity.Provider, scratchRoot: URL = FileManager.default.temporaryDirectory, appVersion: String? = nil) {
        builder = CompositionBuilder(scratchRoot: scratchRoot); appendCheck = nil; pumpObserver = nil; pullCheck = nil
        decodeCheck = nil; writerObservation = nil; self.appVersion = appVersion; self.capacityProvider = capacityProvider
    }
    init(appendCheck: @escaping @Sendable (Int, Int64) throws -> Void,
         pumpObserver: (@Sendable (ExportPumpEvent) -> Void)? = nil,
         pullCheck: (@Sendable (Int) -> Void)? = nil,
         decodeCheck: (@Sendable (Int) -> Void)? = nil,
         writerObservation: WriterBoundaryObservation? = nil,
         appVersion: String? = nil) {
        builder = CompositionBuilder(); self.appendCheck = appendCheck; self.pumpObserver = pumpObserver; self.pullCheck = pullCheck
        self.decodeCheck = decodeCheck; self.writerObservation = writerObservation; self.appVersion = appVersion
        capacityProvider = DiskCapacity.systemVolume
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        guard busy else { busy = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiting.append((id, continuation)) }
            }
        } onCancel: { Task { await self.cancelWaiting(id) } }
    }
    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.0 == id }) else { return }
        waiting.remove(at: index).1.resume(throwing: CancellationError())
    }
    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().1.resume() }
    }

    public func export(_ job: ExportJob, progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> ExportResult {
        try await export(job, additionalOutputs: [], progress: progress)
    }

    /// `gainedAudio` names staged Float32 WAV partials (the CLI's `--audio-out`) that receive the export's loudness
    /// gain and limiter before anything is published (ADR-R47).
    package func export(_ job: ExportJob, additionalOutputs: [(partial: URL, destination: URL)],
                        approvals: [URL: ExportSafety.DestinationApproval]? = nil, gainedAudio: [URL] = [],
                        progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> ExportResult {
        let approved = try approvals ?? transactionPreflight(job, additionalOutputs: additionalOutputs, plannedEditedAudioURL: nil).approvals
        try await acquire()
        defer { release() }
        let id = UUID()
        activeID = id
        defer { activeID = nil; activePumps = nil }
        do {
            return try await withTaskCancellationHandler {
                try await perform(job, additionalOutputs: additionalOutputs, approvals: approved, gainedAudio: gainedAudio, progress: progress)
            } onCancel: {
                ExportInterruptTiming.testOnly?.mark(.cancelRequest)
                Task { await self.cancelActive(id) }
            }
        } catch {
            ExportInterruptTiming.testOnly?.mark(.exportReturned)
            if let failure = error as? VoxClipError, failure.requiresExportRecovery { throw failure }
            if error is VoiceLabRenderCapabilityError { throw error }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw ExportSafety.failure(error, destination: job.outputURL)
        }
    }

    #if DEBUG
    /// Called with the render just before its cover is made (tests).
    static let beforeCover = Mutex<(@Sendable (RenderRequest) async -> Void)?>(nil)
    #endif

    /// A cover JPEG is at most this big.
    static let coverLimit: Int64 = 8 * 1024 * 1024
    static let coverQuality = 0.9

    /// The export's frame at `seconds` of its output, rendered by the export's own composition and compositor, as a JPEG.
    private func coverImage(_ graph: RenderGraph, cover: ExportCover) async throws -> Data {
        let image = Self.coverTitle(cover.title, on: try await coverFrame(graph, seconds: cover.seconds))
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw VoxClipError.exportFailed("Cannot encode the cover")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: Self.coverQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length > 0, Int64(data.length) <= Self.coverLimit else {
            throw VoxClipError.exportFailed("Cannot encode the cover")
        }
        return data as Data
    }

    /// The export's frame `n` that shows at `seconds` of its output: asked for at `n` on the frame grid, so the compositor
    /// draws it at the export's own time and its grain, captions and fades are frame `n`'s, not a time between frames.
    func coverFrame(_ graph: RenderGraph, seconds: Double) async throws -> CGImage {
        guard let composition = graph.composition.copy() as? AVComposition else { throw VoxClipError.exportFailed("Cannot copy the cover's composition") }
        let generator = AVAssetImageGenerator(asset: composition)
        generator.videoComposition = graph.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = Self.coverIndex(graph, seconds: seconds).map { CMTimeMultiply(graph.videoComposition.frameDuration, multiplier: Int32(clamping: $0)) }
            ?? CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        let frame: CGImage = try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { image, _, error in
                if let image { continuation.resume(returning: image) }
                else { continuation.resume(throwing: error ?? VoxClipError.exportFailed("Cannot render the cover")) }
            }
        }
        withExtendedLifetime(generator) {}
        return frame
    }

    /// The rendered frame a cover at `seconds` shows: the one that contains the time, held to the last one the file has
    /// (review 4b, 6 and 12); nil without a frame grid.
    static func coverIndex(_ graph: RenderGraph, seconds: Double) -> Int? {
        let frameDuration = graph.videoComposition.frameDuration
        guard frameDuration.isValid, frameDuration.seconds > 0 else { return nil }
        let render = (graph.videoComposition.instructions.first as? RenderInstruction)?.request
        return RenderFrames.frame(at: seconds, fps: render?.output.fps ?? 1 / frameDuration.seconds, count: render?.frameCount ?? Int(Int32.max))
    }

    static func coverTitle(_ title: String?, on frame: CGImage) -> CGImage {
        guard let title else { return frame }
        let output = CGSize(width: frame.width, height: frame.height)
        let effect = ClipEffect(id: "cover-title", clipId: nil, kind: .title, start: 0, end: 1, text: title, position: .bottom)
        let frames = EffectFrames(input: .init(effects: [effect], soundURLs: [:]))
        let image = CIImage(cgImage: frame)
        guard let overlay = frames.overlay(effect, output: output) else { return frame }
        return CIContext().createCGImage(overlay.composited(over: image), from: image.extent) ?? frame
    }

    /// The cover inside the MP4 (ADR-R48): `MP4CoverEmbed` writes the JPEG as its iTunes `covr` art, which players,
    /// Finder and uploaders read as the attached picture. AVFoundation's writer embeds a `covr` item on macOS 27 and never
    /// on macOS 26 (13 variants on the hosted 26.7.2 runner, doc/publishing.md §7), so VoxClip writes the box itself on
    /// every version. A cover failure leaves the separate JPEG; a sound-credit failure stops publication.
    @discardableResult
    static func embedMetadata(_ jpeg: Data?, comment: String?, in partial: URL,
                              log: @Sendable (String) -> Void = { AVExporter.logger.error("\($0, privacy: .public)") }) async throws -> Bool {
        guard jpeg != nil || comment != nil else { return false }
        do {
            try await MP4CoverEmbed.embed(jpeg, comment: comment, into: partial)
            return jpeg != nil
        } catch {
            guard jpeg != nil else { throw error }
            if let comment { try await MP4CoverEmbed.embed(nil, comment: comment, into: partial) }
            log("cover: the export keeps its cover beside it but not inside the MP4 (\(String(describing: error)))")
            return false
        }
    }

    static let logger = os.Logger(subsystem: "com.voxconvo.voxclip", category: "export")

    private func cancelActive(_ id: UUID) {
        guard activeID == id else { return }
        activePumps?.stop()
        ExportInterruptTiming.testOnly?.mark(.pumpsStopped)
    }

    private struct TransactionPreflight {
        let destination: URL
        let marked: Bool
        let provenanceURL: URL?
        let provenancePartial: URL?
        let srtURL: URL?
        let srtText: String?
        /// The cover JPEG beside the video (ADR-R48), when the job has a cover.
        let coverURL: URL?
        let sidecarLimit: Int64
        let outputNeeds: [DiskCapacity.Need]
        let approvals: [URL: ExportSafety.DestinationApproval]
    }

    /// The CLI calls this before staging WAV. Export calls the same calculation
    /// after the WAV partial exists, when free space already reflects its bytes.
    @discardableResult package func preflightCombinedExport(_ job: ExportJob, editedAudioURL: URL, includeMusic: Bool = false) throws -> [URL: ExportSafety.DestinationApproval] {
        try transactionPreflight(job, additionalOutputs: [], plannedEditedAudioURL: editedAudioURL, includeMusic: includeMusic).approvals
    }

    private func transactionPreflight(_ job: ExportJob,
        additionalOutputs: [(partial: URL, destination: URL)], plannedEditedAudioURL: URL?, includeMusic: Bool = false) throws -> TransactionPreflight {
        let destination = job.outputURL.standardizedFileURL.resolvingSymlinksInPath()
        try ExportSafety.validateDestination(destination)
        let reservedPartial = try ExportSafety.partialURL(for: destination)
        let marked = job.render.voiceLab?.prepared.disclosure.required == true
        if marked { _ = try Self.resolvedAppVersion(explicit: appVersion) }
        let provenanceURL = marked ? URL(fileURLWithPath: destination.path + ".provenance.json") : nil
        let provenancePartial = try provenanceURL.map { url -> URL in
            try ExportSafety.validateDestination(url)
            return try ExportSafety.partialURL(for: url)
        }
        let source = job.render.sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let recordings = Set(job.render.recordings.map { $0.url.standardizedFileURL.resolvingSymlinksInPath().path })
        guard destination != source else { throw VoxClipError.exportFailed("The export must not overwrite the source") }
        let srtURL = job.writeSRT ? (job.srtURL ?? destination.deletingPathExtension().appendingPathExtension("srt")).standardizedFileURL.resolvingSymlinksInPath() : nil
        let timing = job.render.speedTiming
        let srtText = srtURL == nil ? nil : (job.render.captionLayout.map { CaptionSubtitles.srt($0, timing: timing) } ?? Self.srt(job.render.captions, timing: timing))
        if let sidecar = srtURL {
            try ExportSafety.validateDestination(sidecar)
            let sidecarPartial = try ExportSafety.partialURL(for: sidecar)
            guard sidecar != destination, sidecar != reservedPartial,
                  sidecarPartial != destination, sidecar != source,
                  sidecarPartial != source else {
                throw VoxClipError.exportFailed("SRT destination overlaps the video")
            }
        }
        let coverURL = job.cover.map { _ in ExportCover.url(for: destination) }
        if let coverURL {
            try ExportSafety.validateDestination(coverURL)
            guard coverURL != source, coverURL != srtURL else { throw VoxClipError.exportFailed("The cover overlaps another output") }
        }
        let primary = [(destination, reservedPartial)] +
            (srtURL.map { [($0, URL(fileURLWithPath: $0.path + ".partial"))] } ?? []) +
            (coverURL.map { [($0, URL(fileURLWithPath: $0.path + ".partial"))] } ?? []) +
            (provenanceURL.flatMap { url in provenancePartial.map { [(url, $0)] } } ?? [])
        var extras = additionalOutputs
        if let plannedEditedAudioURL {
            let wav = plannedEditedAudioURL.standardizedFileURL.resolvingSymlinksInPath()
            extras.append((try ExportSafety.partialURL(for: wav), wav))
        }
        let allPaths = primary.flatMap { [$0.0, $0.1] } + extras.flatMap { [$0.partial, $0.destination] }
        let normalized = allPaths.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        guard recordings.isDisjoint(with: normalized) else { throw VoxClipError.exportFailed("The export must not overwrite a recording") }
        guard Set(normalized).count == normalized.count, !normalized.contains(source.path) else {
            throw VoxClipError.exportFailed("Export outputs overlap")
        }
        if let music = job.render.music, normalized.contains(music.assetURL.standardizedFileURL.resolvingSymlinksInPath().path) {
            throw VoxClipError.exportFailed("The export must not overwrite the music file")
        }
        if let input = job.render.voiceLab { try Self.preventPaidOverwrite(input, paths: allPaths) }
        if let effects = job.render.effects {
            let assets = Set((Array(effects.imageURLs.values) + Array(effects.soundURLs.values)).map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
            guard allPaths.allSatisfy({ !assets.contains($0.standardizedFileURL.resolvingSymlinksInPath().path) }) else {
                throw VoxClipError.exportFailed("The export must not overwrite an effect asset")
            }
        }
        try Self.preventDemoOverwrite(job.render, paths: allPaths)
        for extra in extras {
            try ExportSafety.validateDestination(extra.destination)
            _ = try ExportSafety.partialURL(for: extra.destination)
        }
        try VoiceLabRenderPreflight.validate(job.render)
        try ContextDemoCompositionRoute.validate(job.render)
        guard job.render.timeline.outputSamples > 0 else { throw VoxClipError.everythingCut }
        let plannedWAVBytes = try plannedEditedAudioURL.map { _ in
            let frames = includeMusic && job.render.music != nil ? job.render.renderedSamples : job.render.timeline.outputSamples
            return try PCMFile.plannedBytes(frames: frames, channels: 2, bits: 32)
        }
        let estimate = job.render.renderedDuration * (Double(job.render.output.videoBitrate) + 192_000) / 8 * 1.5
        guard estimate.isFinite, estimate > 0, estimate < Double(Int64.max / 4) else {
            throw VoxClipError.diskFull(destination.path)
        }
        let mp4Bytes = Int64(ceil(estimate))
        let outputBytes = try DiskCapacity.checkedMultiply(mp4Bytes, marked ? 3 : 2, at: destination)
        let sidecarLimit: Int64 = 16 * 1024 * 1024
        var needs = [DiskCapacity.Need(directory: destination.deletingLastPathComponent(), bytes: outputBytes)]
        for path in primary.map({ $0.0 }) + extras.map(\.destination) {
            needs.append(.init(directory: path.deletingLastPathComponent(), bytes: try DiskCapacity.fileBytes(path)))
        }
        if let srtURL, let srtText { needs.append(.init(directory: srtURL.deletingLastPathComponent(), bytes: Int64(srtText.utf8.count))) }
        if let provenanceURL { needs.append(.init(directory: provenanceURL.deletingLastPathComponent(), bytes: sidecarLimit)) }
        if let coverURL { needs.append(.init(directory: coverURL.deletingLastPathComponent(), bytes: Self.coverLimit)) }
        if let plannedEditedAudioURL, let plannedWAVBytes {
            needs.append(.init(directory: plannedEditedAudioURL.deletingLastPathComponent(), bytes: plannedWAVBytes))
        }
        let outputNeeds = needs
        if let input = job.render.voiceLab, input.prepared.outputPlan.requiresSyntheticRendering {
            needs.append(.init(directory: builder.scratchRoot,
                               bytes: try VoiceLabAudioRenderer.scratchBytes(input: input)))
        }
        try DiskCapacity.check(needs, provider: capacityProvider)
        let approvals = try ExportSafety.approveDestinations(primary.map(\.0) + extras.map(\.destination))
        return TransactionPreflight(destination: destination, marked: marked, provenanceURL: provenanceURL,
                                    provenancePartial: provenancePartial, srtURL: srtURL, srtText: srtText, coverURL: coverURL,
                                    sidecarLimit: sidecarLimit, outputNeeds: outputNeeds, approvals: approvals)
    }

    private func perform(_ job: ExportJob, additionalOutputs: [(partial: URL, destination: URL)],
                         approvals: [URL: ExportSafety.DestinationApproval], gainedAudio: [URL],
                         progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> ExportResult {
        try Task.checkCancellation()
        let started = ContinuousClock.now
        let preflight = try transactionPreflight(job, additionalOutputs: additionalOutputs, plannedEditedAudioURL: nil)
        let destination = preflight.destination
        let marked = preflight.marked
        let provenanceURL = preflight.provenanceURL
        let srtURL = preflight.srtURL
        let srtText = preflight.srtText
        let sidecarLimit = preflight.sidecarLimit
        let outputNeeds = preflight.outputNeeds
        progress(ExportProgress(phase: .preparing, fraction: 0))
        // A grade that needs the clip grade's kernels fails here with its one message, not as a failed frame (looks spec §10).
        if let controls = job.render.clipControls, ClipPicture.needsKernels(ClipGradeRecipe(controls: controls)) { _ = try ClipGradeKernels.require() }
        let graph = try await builder.build(job.render)
        defer { withExtendedLifetime((graph.voiceLabLease, graph.contextDemoLease, graph.musicLease, graph.effectsLease, graph.clipVoiceLease, graph.scene)) {} }
        // Complete or it fails (scene plan 4b, decision 3): every frame and person mask the scene needs is made first, with
        // its own progress; cancelling the export stops it.
        if let scene = graph.scene { try await scene.prepare { progress(ExportProgress(phase: .preparing, fraction: $0)) } }
        guard Self.canUseSourceOnlyVideo(job.render) || graph.videoComposition.customVideoCompositorClass != nil else {
            throw VoxClipError.exportFailed("This export requires the shared frame compositor")
        }
        try DiskCapacity.check(outputNeeds, provider: capacityProvider)
        try Task.checkCancellation()
        let scratch = try ScratchCleanup.createExportDirectory(in: destination.deletingLastPathComponent(), registry: cleanupRegistry)
        let partial = scratch.url.appendingPathComponent("video.mp4.partial")
        let provenancePartial = preflight.provenanceURL.map { _ in scratch.url.appendingPathComponent("provenance.json.partial") }
        var srtPartial: URL?
        var srtScratch: ScratchCleanup.ExportDirectory?
        defer {
            ScratchCleanup.discardExportDirectory(scratch)
            if let srtScratch { ScratchCleanup.discardExportDirectory(srtScratch) }
            ExportInterruptTiming.testOnly?.mark(.partialDeleted)
        }
        if let srtURL {
            let directory = try ScratchCleanup.createExportDirectory(in: srtURL.deletingLastPathComponent(), registry: cleanupRegistry)
            srtScratch = directory
            srtPartial = directory.url.appendingPathComponent("captions.srt.partial")
        }
        let workDirectory = scratch.url.appendingPathComponent("writer", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let output = job.render.output
        // The rendered length: the edited length divided by the clip's speed (design.md §6.9).
        let timeRange = CMTimeRange(start: .zero, duration: CMTime(value: job.render.renderedSamples, timescale: Int32(job.render.timeline.sampleRate)))
        let audioSampleLimit = Int64((job.render.renderedDuration * 48000).rounded())
        // Social loudness (ADR-R47): measure the mix the pump will write, simulate the limiter when it has work, then
        // write it through the same gain and limiter.
        let loudnessPlan = try await Self.socialLoudness(job.loudness, graph: graph, timeRange: timeRange, sampleLimit: audioSampleLimit)
        try Task.checkCancellation()
        guard let videoComposition = graph.composition.copy() as? AVComposition,
              videoComposition.track(withTrackID: graph.videoTrack.trackID) != nil else {
            throw VoxClipError.decodeFailed("Cannot copy export video composition")
        }
        // Composition tracks are already materialized and stay on the export actor.
        let videoTracks = videoComposition.tracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { throw VoxClipError.decodeFailed("Export has no video tracks") }
        let videoReader = try AVAssetReader(asset: videoComposition)
        videoReader.timeRange = timeRange
        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        videoOutput.videoComposition = graph.videoComposition
        videoOutput.alwaysCopiesSampleData = false
        let videoProvider = videoReader.outputProvider(for: videoOutput)
        var audioReader: AVAssetReader?
        var audioProvider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>?
        if !graph.mixedAudioTracks.isEmpty {
            // The voice track alone without music, exactly as before; with music its bed is the second mixed track.
            guard let composition = graph.composition.copy() as? AVComposition else {
                throw VoxClipError.decodeFailed("Cannot copy export audio composition")
            }
            let audioTracks = graph.mixedAudioTracks.compactMap { composition.track(withTrackID: $0.trackID) }
            guard audioTracks.count == graph.mixedAudioTracks.count else { throw VoxClipError.decodeFailed("Cannot copy export audio composition") }
            let reader = try AVAssetReader(asset: composition)
            reader.timeRange = timeRange
            let audioOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: MediaSupport.pcm(rate: 48000, channels: 2))
            audioOutput.audioMix = graph.audioMix
            audioOutput.alwaysCopiesSampleData = false
            audioProvider = reader.outputProvider(for: audioOutput)
            audioReader = reader
        }
        // The cover (ADR-R48): the frame this export renders at its time, through the same compositor (crop, captions,
        // title), embedded as the MP4's cover art and written beside it.
        var coverJPEG: Data?
        if let cover = job.cover {
            #if DEBUG
            if let hook = Self.beforeCover.withLock({ $0 }) { await hook(job.render) }
            #endif
            // The cover frame's graphics and mask are made here, in the task Stop reaches, before its picture is generated:
            // the compositor never waits for them (second review, F).
            if let scene = graph.scene, let index = Self.coverIndex(graph, seconds: cover.seconds) { _ = try await scene.prepare(still: index) }
            coverJPEG = try await coverImage(graph, cover: cover)
        }
        try Task.checkCancellation()
        let writer = try AVAssetWriter(outputURL: partial, fileType: .mp4)
        let credits = job.render.effects?.credits ?? []
        writer.directoryForTemporaryFiles = workDirectory
        writer.shouldOptimizeForNetworkUse = true
        writer.movieTimeScale = 48000
        let compression: [String: Any] = [AVVideoAverageBitRateKey: output.videoBitrate,
            AVVideoExpectedSourceFrameRateKey: output.fps, AVVideoMaxKeyFrameIntervalKey: Int(2 * output.fps),
            AVVideoAllowFrameReorderingKey: true, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC]
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: output.size.width,
            AVVideoHeightKey: output.size.height, AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: MediaSupport.colorProperties,
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw VoxClipError.encoderUnavailable }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.mediaTimeScale = 600
        let videoReceiver = writer.inputReceiver(for: videoInput)
        var audioReceiver: AVAssetWriterInput.SampleBufferReceiver?
        let hasAudio = audioReader != nil
        if hasAudio {
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160000])
            audioReceiver = writer.inputReceiver(for: audioInput)
        }
        let pumps = ExportPumpState(observer: pumpObserver)
        activePumps = pumps
        let videoSamples = ExportSampleReader(reader: videoReader, provider: videoProvider, pump: 0, pumps: pumps, pullCheck: pullCheck, decodeCheck: decodeCheck)
        let audioSamples: ExportSampleReader?
        if let audioReader, let audioProvider {
            audioSamples = ExportSampleReader(reader: audioReader, provider: audioProvider, pump: 1, pumps: pumps, pullCheck: pullCheck, decodeCheck: decodeCheck)
        } else { audioSamples = nil }
        do {
            try Task.checkCancellation()
            guard writer.startWriting() else { throw writer.error ?? VoxClipError.exportFailed("Cannot start export") }
            writer.startSession(atSourceTime: .zero)
            let videoSource = ExportPumpSource(samples: videoSamples, receiver: videoReceiver)
            let audioSource: ExportPumpSource?
            if let audioSamples, let audioReceiver {
                audioSource = ExportPumpSource(samples: audioSamples, receiver: audioReceiver)
            } else { audioSource = nil }
            let (frames, audioSampleCount, loudness) = try await withThrowingTaskGroup(of: (Int, Int64, SocialLoudnessReport?).self) { group in
                group.addTask {
                    (0, try await self.pumpVideo(videoSource, duration: job.render.renderedDuration,
                        frameLimit: Int64(job.render.frameCount),
                        pumps: pumps, started: started, progress: progress), nil)
                }
                group.addTask {
                    let (count, report) = try await self.pumpAudio(audioSource, sampleLimit: audioSampleLimit,
                                                                   loudness: loudnessPlan, pumps: pumps)
                    return (1, count, report)
                }
                var counts: [Int64] = [0, 0]
                var report: SocialLoudnessReport?
                do {
                    for try await (pump, count, written) in group {
                        counts[pump] = count
                        if let written { report = written }
                    }
                } catch {
                    pumps.stop(error)
                    group.cancelAll()
                    throw pumps.failure ?? error
                }
                return (counts[0], counts[1], report)
            }
            videoSamples.cancelAfterJoining()
            audioSamples?.cancelAfterJoining()
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(100))
            activePumps = nil
            progress(ExportProgress(phase: .finalizing, fraction: 1))
            try Task.checkCancellation()
            writer.endSession(atSourceTime: CMTime(value: job.render.renderedSamples, timescale: Int32(job.render.timeline.sampleRate)))
            await writer.finishWriting()
            try Task.checkCancellation()
            guard writer.status == .completed else { throw writer.error ?? VoxClipError.exportFailed("Encoder did not finish") }
            try await Self.embedMetadata(coverJPEG, comment: credits.isEmpty ? nil : credits.joined(separator: "\n"), in: partial)
            try Task.checkCancellation()
            if let loudnessPlan { for wav in gainedAudio { try PCMFile.applyLoudness(loudnessPlan.decision, toFloatWAV: wav) } }
            if let srtPartial, let srtText {
                let descriptor = Darwin.open(srtPartial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let sidecar = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                defer { try? sidecar.close() }
                try sidecar.write(contentsOf: Data(srtText.utf8))
                try sidecar.synchronize()
            }
            try Task.checkCancellation()
            var outputs = [(partial: partial, destination: destination)]
            if let input = job.render.voiceLab, marked, let provenanceURL, let provenancePartial {
                try Self.reserveDisclosureCopy(partial)
                let stagedMP4 = workDirectory.appendingPathComponent("marked.mp4")
                let disclosure = try VoiceLabDisclosureWriter.stage(sourceMP4: partial, stagedMP4: stagedMP4,
                    finalFilename: destination.lastPathComponent, project: input.project, prepared: input.prepared,
                    appVersion: try Self.resolvedAppVersion(explicit: appVersion))
                guard disclosure.sidecarFilename == provenanceURL.lastPathComponent else {
                    throw VoiceLabDisclosureError.invalidMP4
                }
                guard disclosure.sidecarData.count <= sidecarLimit else { throw VoxClipError.diskFull(provenanceURL.path) }
                if let reserved = preflight.provenancePartial, FileManager.default.fileExists(atPath: reserved.path) {
                    throw POSIXError(.EEXIST)
                }
                let descriptor = Darwin.open(provenancePartial.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let sidecar = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                try sidecar.write(contentsOf: disclosure.sidecarData)
                try sidecar.synchronize()
                try sidecar.close()
                outputs[0].partial = disclosure.mp4URL
                outputs.append((provenancePartial, provenanceURL))
            }
            if let srtPartial, let srtURL { outputs.append((srtPartial, srtURL)) }
            if let coverJPEG, let coverURL = preflight.coverURL {
                let coverPartial = scratch.url.appendingPathComponent("cover.jpg.partial")
                try coverJPEG.write(to: coverPartial, options: .withoutOverwriting)
                outputs.append((coverPartial, coverURL))
            }
            let rollbackNeeds = try (outputs + additionalOutputs).map { output in
                DiskCapacity.Need(directory: output.destination.deletingLastPathComponent(),
                                  bytes: try DiskCapacity.fileBytes(output.destination))
            }
            try DiskCapacity.check(rollbackNeeds, provider: capacityProvider)
            try ExportSafety.publishAll(outputs + additionalOutputs, approvals: approvals)
            let elapsed = started.duration(to: .now).components
            return ExportResult(outputURL: destination, srtURL: srtURL, durationSeconds: job.render.renderedDuration,
                                width: output.size.width, height: output.size.height, fps: output.fps, frames: frames,
                                audioSampleRate: 48000, audioSamples: audioSampleCount,
                                videoCodec: "h264", encoder: "h264_videotoolbox",
                                elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18, loudness: loudness,
                                coverURL: coverJPEG == nil ? nil : preflight.coverURL)
        } catch {
            ExportInterruptTiming.testOnly?.mark(.teardownStart)
            pumps.stop(error)
            videoSamples.cancelAfterJoining()
            audioSamples?.cancelAfterJoining()
            ExportInterruptTiming.testOnly?.mark(.readersStopped)
            if writer.status == .writing {
                pumps.writerWillCancel()
                ExportInterruptTiming.testOnly?.mark(.writerCancelStart)
                writer.cancelWriting()
                ExportInterruptTiming.testOnly?.mark(.writerCancelEnd)
            }
            ScratchCleanup.discardExportDirectory(scratch)
            ExportInterruptTiming.testOnly?.mark(.partialDeleted)
            if let failure = error as? VoxClipError, failure.requiresExportRecovery { throw failure }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw ExportSafety.failure(error, destination: destination)
        }
    }

    package nonisolated static func canUseSourceOnlyVideo(_ request: RenderRequest) -> Bool {
        request.recordings.isEmpty && request.voiceLab?.prepared.outputPlan.requiresSyntheticRendering != true &&
        request.contextDemo?.placements.isEmpty != false &&
        !request.motionCues.contains(where: { $0.clipID == request.motionClipID && $0.isValid }) &&
        request.clipControls?.changesPicture != true && request.clipControls?.shape == nil &&
        request.effects?.effects.contains(where: { [.colourLook, .speedForPart, .illustration].contains($0.kind) }) != true &&
        request.style == nil && request.captionLayout == nil && request.captions.words.isEmpty && request.captions.pages.isEmpty
    }

    private nonisolated static func preventDemoOverwrite(_ request: RenderRequest, paths: [URL]) throws {
        guard request.contextDemo != nil else { return }
        guard let root = request.contextDemoRoot else {
            if request.contextDemo?.placements.isEmpty == false { throw ContextDemoCompositionError.unsafePath }
            return
        }
        guard root.isFileURL else { throw ContextDemoCompositionError.unsafePath }
        let protected = root.appendingPathComponent("context-demo", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
        guard paths.allSatisfy({ path in
            let resolved = path.standardizedFileURL.resolvingSymlinksInPath().path
            return resolved != protected && !resolved.hasPrefix(protected + "/")
        }) else {
            throw VoxClipError.exportFailed("The export must not overwrite a context-demo recording")
        }
    }

    private nonisolated static func reserveDisclosureCopy(_ source: URL) throws {
        let bytes = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard bytes > 0 else { throw VoxClipError.diskFull(source.path) }
        try DiskCapacity.check([.init(directory: source.deletingLastPathComponent(), bytes: bytes)])
    }

    static func resolvedAppVersion(explicit: String?, bundle: Bundle = .main) throws -> String {
        guard let version = explicit ?? bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty, version != "0.0.0", !version.contains("/"), !version.contains("\\") else {
            throw VoxClipError.exportFailed("App version is unavailable for provenance")
        }
        return version
    }

    private nonisolated static func preventPaidOverwrite(_ input: VoiceLabRenderInput, paths: [URL]) throws {
        let outputs = Set(paths.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
        for asset in input.project.voiceLab.assets ?? [] {
            let paid = input.paidRoot.appendingPathComponent(asset.file).standardizedFileURL.resolvingSymlinksInPath().path
            guard !outputs.contains(paid) else { throw VoxClipError.exportFailed("Export must not overwrite a Voice Lab asset") }
        }
    }

    private nonisolated func pumpVideo(_ source: ExportPumpSource,
                           duration: Double, frameLimit: Int64,
                           pumps: ExportPumpState, started: ContinuousClock.Instant,
                           progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> Int64 {
        let receiver = source.receiver
        do {
            try Task.checkCancellation()
            try pumps.checkRunning()
            try source.samples.start()
            var frames: Int64 = 0
            var lastProgress = started
            while true {
                try Task.checkCancellation()
                try pumps.checkRunning()
                guard let sample = try await source.samples.next() else { break }
                try pumps.checkRunning()
                if frames >= frameLimit { continue }
                try Task.checkCancellation()
                try appendCheck?(0, frames)
                try pumps.checkRunning()
                var observed: WriterBoundarySample?
                while try !pumps.append({
                    observed = try writerObservation?.frames.contains(frames) == true
                        ? writerObservation?.capture(sample, frame: frames) : nil
                    return try receiver.appendImmediately(sample)
                }) {
                    try Task.checkCancellation()
                    try pumps.checkRunning()
                    try await Task.sleep(for: .milliseconds(1))
                }
                if let observed { writerObservation?.receive(observed) }
                frames += 1
                if lastProgress.duration(to: .now) >= .milliseconds(100) {
                    progress(ExportProgress(phase: .encoding, fraction: min(1, max(0, sample.presentationTimeStamp.seconds / duration))))
                    lastProgress = .now
                }
            }
            pumps.finishInput { receiver.finish() }
            return frames
        } catch {
            pumps.stop(error)
            throw error
        }
    }

    /// The social loudness plan of the mix `perform` writes (ADR-R47), or nil with loudness off or without audio:
    /// one pass measures it; when the gain leaves the limiter work, one or two more run the gain and the limiter
    /// offline and land the gain on target (`SocialLoudness.landing`).
    static func socialLoudness(_ setting: ExportLoudness, graph: RenderGraph, timeRange: CMTimeRange,
                               sampleLimit: Int64, isolation: isolated (any Actor)? = #isolation) async throws -> ExportLoudnessPlan? {
        guard setting == .social, !graph.mixedAudioTracks.isEmpty else { return nil }
        var meter = try SocialLoudnessMeter(sampleRate: 48_000, channels: 2)
        try await readMix(graph: graph, timeRange: timeRange, sampleLimit: sampleLimit) { try meter.append($0) }
        let measurement = meter.finish()
        let plan = SocialLoudness.decide(measuredLufs: measurement.integratedLufs(), truePeakDbtp: measurement.truePeakDbtp)
        var trials: [(gainDb: Double, lufs: Double?)] = []
        while true {
            switch SocialLoudness.landing(plan, truePeakDbtp: measurement.truePeakDbtp, trials: trials) {
            case .settled(let decision):
                return ExportLoudnessPlan(measurement: measurement, decision: decision)
            case .simulate(let gain):
                var stage = try ExportLoudnessStage(gainDb: gain, limiting: true)
                try await readMix(graph: graph, timeRange: timeRange, sampleLimit: sampleLimit) { try stage.process($0) { _ in } }
                try stage.finish { _ in }
                trials.append((gain, stage.measured()?.integratedLufs()))
            }
        }
    }

    /// The mix `perform` writes, read offline: the export's own composition, mixed tracks, audio mix and time range
    /// at 48 kHz Float32 stereo, cut to `sampleLimit` frames and padded with silence to it.
    static func readMix(graph: RenderGraph, timeRange: CMTimeRange, sampleLimit: Int64,
                        isolation: isolated (any Actor)? = #isolation,
                        _ body: (UnsafeBufferPointer<Float>) throws -> Void) async throws {
        guard let composition = graph.composition.copy() as? AVComposition else {
            throw VoxClipError.decodeFailed("Cannot copy export audio composition")
        }
        let tracks = graph.mixedAudioTracks.compactMap { composition.track(withTrackID: $0.trackID) }
        guard tracks.count == graph.mixedAudioTracks.count else { throw VoxClipError.decodeFailed("Cannot copy export audio composition") }
        let reader = try AVAssetReader(asset: composition)
        reader.timeRange = timeRange
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: MediaSupport.pcm(rate: 48000, channels: 2))
        output.audioMix = graph.audioMix
        output.alwaysCopiesSampleData = false
        let provider = reader.outputProvider(for: output)
        var scratch: [Float] = []
        guard reader.startReading() else { throw reader.error ?? VoxClipError.decodeFailed("Cannot measure the export audio") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var frames: Int64 = 0
        while let sample = try await MediaReadQueue.next(provider) {
            try Task.checkCancellation()
            let count = Int(min(Int64(sample.sampleCount), max(0, sampleLimit - frames)))
            guard count > 0 else { continue }
            try ExportLoudnessPass.copy(sample, frames: count, into: &scratch)
            try scratch.withUnsafeBufferPointer { try body(UnsafeBufferPointer(rebasing: $0[0..<(2 * count)])) }
            frames += Int64(count)
        }
        guard reader.status == .completed else { throw reader.error ?? VoxClipError.decodeFailed("The export audio did not finish") }
        try ExportLoudnessPass.pad(from: frames, to: sampleLimit, body)
    }

    /// Feeds the AAC writer: the mix as composed with loudness off, otherwise through the export's gain and limiter
    /// (`ExportLoudnessStage`), whose lookahead the pump flushes after the last frame. Returns the frames written and,
    /// with social loudness, the report of what was written.
    private nonisolated func pumpAudio(_ source: ExportPumpSource?, sampleLimit: Int64, loudness: ExportLoudnessPlan?,
                                       pumps: ExportPumpState) async throws -> (Int64, SocialLoudnessReport?) {
        guard let source else { return (0, nil) }
        let receiver = source.receiver
        do {
            try Task.checkCancellation()
            try pumps.checkRunning()
            try source.samples.start()
            var stage = try loudness.map { try ExportLoudnessStage(gainDb: $0.decision.gainDb, limiting: $0.decision.limiting) }
            var pending: [ExportLoudnessPass.Sample] = []
            var frames: Int64 = 0, written: Int64 = 0, input: [Float] = []
            func send(_ buffers: [ExportLoudnessPass.Sample]) async throws {
                for buffer in buffers {
                    try appendCheck?(1, written)
                    try pumps.checkRunning()
                    while try !pumps.append({ try receiver.appendImmediately(buffer) }) {
                        try Task.checkCancellation()
                        try pumps.checkRunning()
                        try await Task.sleep(for: .milliseconds(1))
                    }
                    written += Int64(buffer.sampleCount)
                }
            }
            func staged(_ values: UnsafeBufferPointer<Float>) throws {
                pending.append(try ExportLoudnessPass.buffer(values, start: written + Int64(pending.reduce(0) { $0 + $1.sampleCount })))
            }
            while true {
                try Task.checkCancellation()
                try pumps.checkRunning()
                guard let sample = try await source.samples.next() else { break }
                try pumps.checkRunning()
                let count = min(Int64(sample.sampleCount), max(0, sampleLimit - frames))
                guard count > 0 else { continue }
                if stage != nil {
                    try ExportLoudnessPass.copy(sample, frames: Int(count), into: &input)
                    try input.withUnsafeBufferPointer { try stage!.process(UnsafeBufferPointer(rebasing: $0[0..<(2 * Int(count))]), staged) }
                    try await send(pending); pending = []
                } else {
                    try await send(count == sample.sampleCount ? [sample] : Array(sample.splitSamples().prefix(Int(count))))
                }
                frames += count
            }
            while frames < sampleLimit, !pumps.stopped {
                try Task.checkCancellation()
                let count = Int(min(8192, sampleLimit - frames))
                if stage != nil {
                    let silence = [Float](repeating: 0, count: 2 * count)
                    try silence.withUnsafeBufferPointer { try stage!.process($0, staged) }
                    try await send(pending); pending = []
                } else {
                    try await send([try MediaSupport.silentExportAudio(start: frames, count: count)])
                }
                frames += Int64(count)
            }
            if stage != nil, !pumps.stopped {
                try stage!.finish(staged)
                try await send(pending); pending = []
            }
            pumps.finishInput { receiver.finish() }
            guard let loudness, var finished = stage else { return (written, nil) }
            let output = finished.measured()
            return (written, SocialLoudness.report(measurement: loudness.measurement, decision: loudness.decision,
                                                   limiter: finished.limiter, output: output))
        } catch {
            pumps.stop(error)
            throw error
        }
    }

    static func srt(_ track: CaptionTrack, speed: Double = 1) -> String { srt(track, timing: .init(speed: speed)) }

    static func srt(_ track: CaptionTrack, timing: ClipSpeedTiming) -> String {
        func timestamp(_ time: Double) -> String {
            let milliseconds = max(0, Int((time * 1000).rounded()))
            return String(format: "%02d:%02d:%02d,%03d", milliseconds / 3600000,
                          milliseconds / 60000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
        }
        return track.pages.filter { $0.end > $0.start }.enumerated().map { index, page in
            let validLines = !page.lines.isEmpty && page.lines.allSatisfy { line in
                line.words.allSatisfy { track.words.indices.contains($0) }
            }
            let text = !validLines ? page.words.map(\.text).joined(separator: " ") : page.lines.map { line in
                line.words.map { track.words[$0].text }.joined(separator: " ")
            }.joined(separator: "\n")
            return "\(index + 1)\n\(timestamp(timing.rendered(page.start))) --> \(timestamp(timing.rendered(page.end)))\n\(text)\n\n"
        }.joined()
    }

    public func writeEditedAudio(_ request: RenderRequest, to destination: URL) async throws {
        let destination = destination.standardizedFileURL.resolvingSymlinksInPath()
        let approval = try ExportSafety.approveDestinations([destination])[destination]
        let partial = try await stageEditedAudio(request, to: destination)
        defer { ExportSafety.discardPartial(partial) }
        do {
            try Task.checkCancellation()
            try ExportSafety.publish(partial, to: destination, approval: approval)
        } catch {
            if error is VoiceLabRenderCapabilityError { throw error }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw ExportSafety.failure(error, destination: destination)
        }
    }

    package func stageEditedAudio(_ request: RenderRequest, to destination: URL, includeMusic: Bool = false) async throws -> URL {
        try await acquire(); defer { release() }
        let id = UUID()
        activeID = id
        defer { activeID = nil; activePumps = nil }
        do {
            return try await withTaskCancellationHandler {
                try await performEditedAudio(request, to: destination, includeMusic: includeMusic && request.music != nil)
            } onCancel: { Task { await self.cancelActive(id) } }
        } catch {
            if error is VoiceLabRenderCapabilityError { throw error }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            let failure = ExportSafety.failure(error, destination: destination)
            switch failure {
            case .diskFull: throw VoxClipError.diskFull(destination.path)
            case .exportFailed(let details): throw VoxClipError.exportFailed("\(destination.path): \(details)")
            default: throw failure
            }
        }
    }

    private func performEditedAudio(_ request: RenderRequest, to destination: URL, includeMusic: Bool) async throws -> URL {
        try Task.checkCancellation()
        let destination = destination.standardizedFileURL.resolvingSymlinksInPath()
        try ExportSafety.validateDestination(destination)
        _ = try ExportSafety.partialURL(for: destination)
        guard destination != request.sourceURL.standardizedFileURL.resolvingSymlinksInPath(),
              !request.recordings.contains(where: { $0.url.standardizedFileURL.resolvingSymlinksInPath() == destination }) else {
            throw VoxClipError.exportFailed("Unsafe audio destination")
        }
        if let input = request.voiceLab {
            try Self.preventPaidOverwrite(input, paths: [destination, URL(fileURLWithPath: destination.path + ".partial")])
        }
        try Self.preventDemoOverwrite(request, paths: [destination, URL(fileURLWithPath: destination.path + ".partial")])
        let synthetic = request.voiceLab?.prepared.outputPlan.requiresSyntheticRendering == true
        guard request.timeline.outputSamples >= 0 else { throw VoxClipError.diskFull(destination.path) }
        let expectedFrames = includeMusic ? request.renderedSamples : request.timeline.outputSamples
        let bytes = try PCMFile.plannedBytes(frames: expectedFrames, channels: 2, bits: 32)
        var needs = [DiskCapacity.Need(directory: destination.deletingLastPathComponent(),
                                       bytes: try DiskCapacity.checkedAdd(bytes, DiskCapacity.fileBytes(destination), at: destination))]
        if synthetic, let input = request.voiceLab {
            needs.append(.init(directory: builder.scratchRoot,
                               bytes: try VoiceLabAudioRenderer.scratchBytes(input: input)))
        }
        try DiskCapacity.check(needs, provider: capacityProvider)
        let graph = try await builder.build(includeMusic ? request : request.withoutMusic.withoutClipControls)
        defer { withExtendedLifetime((graph.voiceLabLease, graph.contextDemoLease, graph.musicLease, graph.effectsLease, graph.clipVoiceLease)) {} }
        let tracks = includeMusic ? graph.mixedAudioTracks : [graph.audioTrack].compactMap { $0 }
        guard !tracks.isEmpty else { throw VoxClipError.noAudioTrack }
        let reader = try AVAssetReader(asset: graph.composition)
        if includeMusic {
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: expectedFrames, timescale: Int32(request.timeline.sampleRate)))
        }
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: MediaSupport.pcm(rate: request.timeline.sampleRate, channels: 2))
        output.audioMix = graph.audioMix; output.alwaysCopiesSampleData = false
        let provider = reader.outputProvider(for: output)
        let temporary = try ExportSafety.preparePartial(for: destination, registry: cleanupRegistry)
        var prepared = false
        defer { if !prepared { ExportSafety.discardPartial(temporary) } }
        let wav = try PCMFile(url: temporary, rate: Int(request.timeline.sampleRate), channels: 2, float: true)
        do {
            guard reader.startReading() else { throw VoxClipError.decodeFailed("Cannot read edited audio") }
            while let ready = try await MediaReadQueue.next(provider) {
                try Task.checkCancellation()
                let data = try ready.withUnsafeSampleBuffer { sample -> Data in
                    guard let block = CMSampleBufferGetDataBuffer(sample) else { throw VoxClipError.decodeFailed("Missing PCM data") }
                    var data = Data(count: CMBlockBufferGetDataLength(block))
                    let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
                    guard status == noErr else { throw VoxClipError.decodeFailed("Cannot copy PCM") }
                    return data
                }
                try wav.append(data)
            }
            try Task.checkCancellation()
            guard reader.status == .completed else { throw VoxClipError.decodeFailed(reader.error?.localizedDescription ?? "Edited audio did not finish") }
            let deficit = expectedFrames - wav.frames
            if includeMusic {
                try wav.finish(expectedFrames: expectedFrames)
            } else if !synthetic, deficit > 0, let last = request.plan.kept.last {
                let sourceEnd = try await decodedSourceAudioEnd(request)
                let missingTail = max(0, last.endSample - max(last.startSample, sourceEnd))
                if deficit == missingTail {
                    try Task.checkCancellation()
                    try wav.finish(expectedFrames: request.timeline.outputSamples)
                } else {
                    throw VoxClipError.exportFailed("Edited audio has \(wav.frames) samples, expected \(request.timeline.outputSamples)")
                }
            } else {
                try wav.finish()
            }
            guard wav.frames == expectedFrames else {
                throw VoxClipError.exportFailed("Edited audio has \(wav.frames) samples, expected \(expectedFrames)")
            }
            prepared = true
            return temporary
        } catch {
            reader.cancelReading(); try? wav.handle.close(); ExportSafety.discardPartial(temporary)
            if Task.isCancelled { throw CancellationError() }
            throw ExportSafety.failure(error, destination: destination)
        }
    }

    private func decodedSourceAudioEnd(_ request: RenderRequest) async throws -> Int64 {
        let asset = AVURLAsset(url: request.sourceURL)
        guard let track = try await MediaSupport.audioTrack(in: asset) else { throw VoxClipError.noAudioTrack }
        let range = try await track.load(.timeRange)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: max(range.start, range.end - CMTime(seconds: 1, preferredTimescale: 48000)), end: range.end)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: MediaSupport.pcm(rate: request.plan.sampleRate, channels: 2))
        output.alwaysCopiesSampleData = false
        let provider = reader.outputProvider(for: output)
        guard reader.startReading() else { throw VoxClipError.decodeFailed("Cannot verify the source audio tail") }
        defer { reader.cancelReading() }
        var end: Int64?
        while let sample = try await MediaReadQueue.next(provider) {
            try Task.checkCancellation()
            end = Int64((sample.presentationTimeStamp.seconds * request.plan.sampleRate).rounded()) + Int64(sample.sampleCount)
        }
        guard reader.status == .completed, let end else { throw VoxClipError.decodeFailed("Cannot verify the source audio tail") }
        return end
    }
}

/// Sequential per-window exports; architecture §7.1.
public actor ExportQueue: Exporter {
    private let exporter: any Exporter
    private var busy = false
    private var waiting: [(UUID, CheckedContinuation<Void, any Error>)] = []
    private var continuations: [UUID: AsyncStream<ExportProgress>.Continuation] = [:]
    public init(exporter: any Exporter = AVExporter()) { self.exporter = exporter }
    public func export(_ job: ExportJob, progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> ExportResult {
        try Task.checkCancellation()
        if busy {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { waiting.append((id, continuation)) }
                }
            } onCancel: { Task { await self.cancelWaiting(id) } }
        }
        busy = true
        defer { if waiting.isEmpty { busy = false } else { waiting.removeFirst().1.resume() } }
        try Task.checkCancellation()
        let listeners = Array(continuations.values)
        return try await exporter.export(job) { value in
            progress(value)
            for continuation in listeners { continuation.yield(value) }
        }
    }
    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.0 == id }) else { return }
        waiting.remove(at: index).1.resume(throwing: CancellationError())
    }
    public func progress() -> AsyncStream<ExportProgress> {
        let id = UUID()
        let stream = AsyncStream<ExportProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuations[id] = stream.continuation
        stream.continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        return stream.stream
    }
    private func remove(_ id: UUID) { continuations.removeValue(forKey: id) }
}
