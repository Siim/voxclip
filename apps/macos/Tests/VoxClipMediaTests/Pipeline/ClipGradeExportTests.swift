@preconcurrency import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

/// Where the synthetic clip is written; removed when the test process exits.
private let gradeClipRoot: URL = {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-grade-clip-\(UUID().uuidString)", isDirectory: true)
    atexit { try? FileManager.default.removeItem(at: gradeClipRoot) }
    return root
}()

/// The clip grade at the export seam and in stills (looks spec 2026-11-28, sections 11.2 and 11.3). The clip is synthetic:
/// shared/looks/test-card.png over a gradient that moves every frame, 2 s at 30 fps, never footage. It carries Warm Print at
/// 70% with the reference task's edits, a Fix, a vignette and grain; frames are read where the exporter reads them, before
/// the encoder.
@Suite(.serialized, .offlineFixtures) struct ClipGradeExportTests {
    private struct LUTVector: Decodable {
        let cube: String
        let input: [Int]?
        let conversion: String?
        let amount: Int
        let expected: [Int]
    }

    @Test func importedLookInterpolatesExtendedSamplesBeforeAmount() throws {
        let fixture = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-render/camera-lut-renders.json")
        let vector = try #require(JSONDecoder().decode([String: LUTVector].self, from: Data(contentsOf: fixture))["extendedLook"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("extended.cube")
        try Data(vector.cube.utf8).write(to: source)
        let library = ImportedLUTLibrary(dataDirectory: directory)
        let entry = try library.importFile(at: source)
        let recipe = ClipGradeRecipe(look: .original, adjustments: nil, grade: .init(preset: entry.id, amount: vector.amount))
        let input = try #require(vector.input).map { CGFloat($0) / 255 }
        let samples = try Self.floats(ClipPicture.grade(CIImage(color: CIColor(red: input[0], green: input[1], blue: input[2])),
                                                       recipe: recipe, library: library))
        for (sample, expected) in zip(samples, vector.expected) { #expect(abs(sample * 255 - Float(expected)) <= 2) }
    }

    @Test func savedDLogMDefaultAndImportedLookMatchInPreviewAndExport() async throws {
        let fixtures = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-render")
        let vectors = try JSONDecoder().decode([String: LUTVector].self, from: Data(contentsOf: fixtures.appendingPathComponent("camera-lut-renders.json")))
        let vector = try #require(vectors["stacked"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = ImportedLUTLibrary(dataDirectory: directory)
        func importTable(_ text: String, named title: String) throws -> String {
            let source = directory.appendingPathComponent(title).appendingPathExtension("cube")
            try Data(text.utf8).write(to: source)
            return try library.importFile(at: source).id
        }
        let conversion = try importTable(#require(vector.conversion), named: "conversion")
        let look = try importTable(vector.cube, named: "look")
        try library.setDLogMDefault(conversion)
        var controls = ProjectClipControls(clipId: "synthetic-camera")
        controls.colorGrade = .init(preset: look, amount: vector.amount)
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 16_000, kept: [MediaInterval(startSample: 0, endSample: 16_000)])
        let output = OutputSpec(size: PixelSize(width: 512, height: 64), fps: 30, videoBitrate: 4_000_000)
        let source = fixtures.appendingPathComponent("apple-log-gradient.mov")
        var request = RenderRequest(sourceURL: source, plan: plan, output: output)
        request.sourceContentKey = "synthetic-camera"
        request.recordingLogChoices = RecordingLogChoice.read(RecordingLogChoice.setting("d-log-m", for: "synthetic-camera", in: nil))
        request.cameraLUTLibrary = ImportedLUTLibrary(dataDirectory: directory)
        request.dLogMLUT = request.cameraLUTLibrary?.dLogMDefault
        request.clipControls = controls
        request.forPreview = true
        let previewGraph = try await CompositionBuilder().build(request)
        let still = try await ClipStillFrame.capture(previewGraph, renderedSeconds: 0)
        let preview = try Self.frame(try await still.still(colorOf: controls))
        request.forPreview = false
        let exportGraph = try await CompositionBuilder().build(request)
        let exported = try await Self.exportFrames(exportGraph, [0])
        let export = try #require(exported[0])
        for frame in [preview, export] {
            let actual = frame.rgb(frame.width / 2, frame.height / 2)
            for (sample, expected) in zip(actual, vector.expected) { #expect(abs(sample - expected) <= 3) }
        }
    }

    @Test func detectsNativeAppleLogInTheSharedGradientMovie() async throws {
        let fixture = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-render/apple-log-gradient.mov")
        #expect(await AVMediaProbe.cameraLogProfile(at: fixture) == .appleLog)
    }

    @Test(arguments: ["d-log-m", "auto"])
    func dissolveConvertsEachRecordingBeforeBlending(_ choice: String) async throws {
        let fixtures = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-render")
        let source = fixtures.appendingPathComponent("apple-log-gradient.mov")
        let plain = fixtures.appendingPathComponent("untagged-log-gradient.mov")
        let vectors = try JSONDecoder().decode([String: LUTVector].self, from: Data(contentsOf: fixtures.appendingPathComponent("camera-lut-renders.json")))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cube = directory.appendingPathComponent("conversion.cube")
        try Data(#require(vectors["stacked"]?.conversion).utf8).write(to: cube)
        let library = ImportedLUTLibrary(dataDirectory: directory)

        let outgoing = MediaInterval(startSample: 4_800, endSample: 14_400)
        let incoming = MediaInterval(startSample: 24_000, endSample: 33_600)
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 38_400, kept: [outgoing, incoming])
        var request = Self.gradientRequest(source)
        request.plan = plan
        request.sourceContentKey = "log-take"
        request.recordings = [
            .init(region: .init(key: "log-take", label: "Log", colourIndex: 0, offsetSamples: 0,
                                durationSamples: 19_200, gainDb: 0, prefix: ""), url: source),
            .init(region: .init(key: "plain-take", label: "Plain", colourIndex: 1, offsetSamples: 19_200,
                                durationSamples: 19_200, gainDb: 0, prefix: ""), url: plain)
        ]
        request.spanSources = ["log-take", "plain-take"]
        request.recordingLogChoices = ["plain-take": "none"]
        if choice != "auto" { request.recordingLogChoices["log-take"] = choice }
        request.cameraLUTLibrary = library
        request.dLogMLUT = try library.importFile(at: cube).id

        let cut = try await CompositionBuilder().build(request, includesSourceAudio: false)
        let references = try await Self.exportFrames(cut, [5, 6])
        let left = try #require(references[5])
        let right = try #require(references[6])
        request.storyPictureJoins = [.init(kind: .dissolve, seam: 9_600, halfLength: 4_800, requestedHalfLength: 4_800,
                                           outgoing: outgoing, incoming: incoming)]
        let dissolve = try await CompositionBuilder().build(request, includesSourceAudio: false)
        let indices = [5, 6, 7]
        let blended = try await Self.exportFrames(dissolve, indices)
        var largestError = 0.0
        for index in indices {
            let frame = try #require(blended[index])
            let progress = Double(index - 3) / 6
            for column in [64, 192, 320, 448] {
                let row = frame.height / 2
                let sides = zip(left.rgb(column, row), right.rgb(column, row))
                for (sample, (outgoing, incoming)) in zip(frame.rgb(column, row), sides) {
                    let expected = Double(outgoing) * (1 - progress) + Double(incoming) * progress
                    largestError = max(largestError, abs(Double(sample) - expected))
                }
            }
        }
        #expect(largestError <= 3)
    }

    @Test func taggedTenBitGradientKeepsItsLevelsInPreviewAndExport() async throws {
        let fixture = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-render/apple-log-gradient.mov")
        try await Self.checkGradientLevels(Self.gradientRequest(fixture), minimum: 96)
        let nonLog = try await CompositionBuilder().build(Self.request(Self.clip(), controls: nil))
        #expect(nonLog.videoComposition.customVideoCompositorClass == FrameCompositor.self)
    }

    @Test func manualDLogMDefaultKeepsUntaggedTenBitGradientLevels() async throws {
        let fixture = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/clip-render/untagged-log-gradient.mov")
        try #require(await AVMediaProbe.cameraLogProfile(at: fixture) == nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("conversion.cube")
        try Data("LUT_1D_SIZE 2\nDOMAIN_MAX 0.5 0.5 0.5\n0 0 0\n1 1 1\n".utf8).write(to: source)
        let library = ImportedLUTLibrary(dataDirectory: directory)
        try library.setDLogMDefault(library.importFile(at: source).id)
        var request = Self.gradientRequest(fixture)
        request.sourceContentKey = "untagged-camera"
        request.recordingLogChoices = RecordingLogChoice.read(RecordingLogChoice.setting("d-log-m", for: "untagged-camera", in: nil))
        request.cameraLUTLibrary = ImportedLUTLibrary(dataDirectory: directory)
        request.dLogMLUT = try #require(request.cameraLUTLibrary?.dLogMDefault)
        try await Self.checkGradientLevels(request, minimum: 128)
    }

    private static func gradientRequest(_ fixture: URL) -> RenderRequest {
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 16_000, kept: [MediaInterval(startSample: 0, endSample: 16_000)])
        let output = OutputSpec(size: PixelSize(width: 512, height: 64), fps: 30, videoBitrate: 4_000_000)
        return RenderRequest(sourceURL: fixture, plan: plan, output: output)
    }

    private static func checkGradientLevels(_ input: RenderRequest, minimum: Int) async throws {
        var request = input
        request.forPreview = true
        let previewGraph = try await CompositionBuilder().build(request)
        let preview = try await ClipStillFrame.capture(previewGraph, renderedSeconds: 0)
        let previewFrame = try Self.frame(try await preview.still(colorOf: nil))
        request.forPreview = false
        let exportGraph = try await CompositionBuilder().build(request)
        let exported = try await Self.exportFrames(exportGraph, [0])
        let export = try #require(exported[0])
        for (stage, frame) in [("preview", previewFrame), ("export", export)] {
            let levels = Set((0..<frame.width).map { frame.rgb($0, frame.height / 2)[0] })
            #expect(levels.count > minimum, "Distinct \(stage) levels: \(levels.count)")
        }
    }

    @Test func importedLookMixesTheLibraryTableTowardIdentity() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("synthetic.cube")
        try Data("LUT_1D_SIZE 2\n0 0 0\n0 1 1\n".utf8).write(to: source)
        let library = ImportedLUTLibrary(dataDirectory: directory)
        let entry = try library.importFile(at: source)
        try FileManager.default.removeItem(at: source)
        let recipe = ClipGradeRecipe(look: .original, adjustments: nil, grade: .init(preset: entry.id, amount: 50))
        let input = CIImage(color: CIColor(red: 0.8, green: 0.5, blue: 0.1))
        let output = try ClipPicture.grade(input, recipe: recipe, library: library)
        let samples = Self.floats(output)
        #expect(abs(samples[0] - 0.4) < 0.012)
        #expect(abs(samples[1] - 0.5) < 0.012)
        #expect(abs(samples[2] - 0.1) < 0.012)
    }

    @Test func taggedAppleLogPassesThroughTheCompositorBeforeLooks() throws {
        let shades: [UInt8] = [38, 53, 124, 177]
        var buffer: CVPixelBuffer?
        let size = CGSize(width: Self.width, height: Self.height)
        let status = CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_32BGRA, nil, &buffer)
        try #require(status == kCVReturnSuccess)
        let source = try #require(buffer)
        CVPixelBufferLockBaseAddress(source, [])
        let base = try #require(CVPixelBufferGetBaseAddress(source)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(source)
        for row in 0..<Self.height {
            for column in 0..<Self.width {
                let offset = row * stride + column * 4
                let shade = shades[column * shades.count / Self.width]
                base[offset] = shade
                base[offset + 1] = shade
                base[offset + 2] = shade
                base[offset + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(source, [])
        CVBufferSetAttachment(source, kCVImageBufferLogTransferFunctionKey, kCVImageBufferLogTransferFunction_AppleLog, .shouldPropagate)
        let timeline = Self.request(URL(fileURLWithPath: "/tmp/synthetic-camera-log.mov"), controls: nil)
        let instruction = RenderInstruction(timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600)),
                                            sourceTrackID: 1, request: timeline)
        let request = StillFrameRequest(compositionTime: .zero, renderSize: size, frames: [1: source])
        let rendered = try FrameCompositor.framedPicture(request, instruction: instruction)
        let samples = Self.floats(rendered.image)
        for (index, shade) in shades.enumerated() {
            let expected = CameraLogProfile.appleLogToDisplay(SIMD3(repeating: Double(shade) / 255))
            let column = (index * 2 + 1) * Self.width / (shades.count * 2)
            let offset = (Self.height / 2 * Self.width + column) * 4
            #expect(abs(Double(samples[offset]) - expected.x) < 0.012)
        }
    }

    static let output = OutputSpec(size: PixelSize(width: 360, height: 640), fps: 30, videoBitrate: 4_000_000)
    static let width = 360, height = 640
    static let context: CIContext = {
        let options: [CIContextOption: Any] = [.workingColorSpace: NSNull(), .cacheIntermediates: false]
        return MTLCreateSystemDefaultDevice().map { CIContext(mtlDevice: $0, options: options) } ?? CIContext(options: options)
    }()

    static func request(_ source: URL, controls: ProjectClipControls?) -> RenderRequest {
        let plan = EditPlan(sampleRate: 48000, totalSamples: 96000, kept: [MediaInterval(startSample: 0, endSample: 96000)])
        var request = RenderRequest(sourceURL: source, plan: plan, output: output)
        request.clipControls = controls
        return request
    }

    static func library() throws -> ClipLookLibrary { try ClipLookLibrary.load(shared: SharedResources(root: FixtureLoader.sharedRoot())) }

    /// Warm Print at `amount` with the reference task's Highlights and Vibrance, a Fix, a vignette and its grain.
    static func warmPrint(amount: Int = 70, vignette: Int = 35, grain: Int? = nil) throws -> ProjectClipControls {
        var controls = ProjectClipControls(clipId: "clip-main")
        controls.applyLook(try #require(try library().look("warmPrint")), amount: amount, fix: ClipColorFix(exposure: 12, temperature: -10, tint: 6))
        controls.colorGrade?.highlights = -15
        controls.colorGrade?.vibrance = 20
        controls.colorGrade?.vignette = vignette
        if let grain { controls.colorGrade?.grain = grain }
        return controls
    }

    // MARK: The synthetic clip

    private static let clipTask = Task { try await makeClip() }
    static func clip() async throws -> URL { try await clipTask.value }

    private static func makeClip() async throws -> URL {
        try FileManager.default.createDirectory(at: gradeClipRoot, withIntermediateDirectories: true)
        let url = gradeClipRoot.appendingPathComponent("test-card.mov")
        let cardURL = try FixtureLoader.sharedRoot().appendingPathComponent("looks/test-card.png")
        let card = try #require(CGImageSourceCreateWithURL(cardURL as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let (width, height) = (640, 360)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoColorPropertiesKey: MediaSupport.colorProperties,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000, AVVideoMaxKeyFrameIntervalKey: 30]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<60 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(1))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            // A gradient that slides 3 px a frame: red across, green down, blue against both.
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * stride + 4 * x, shifted = (x + 3 * frame) % 256
                    base[offset] = UInt8(255 - (shifted + y / 2) % 256); base[offset + 1] = UInt8(y * 255 / (height - 1))
                    base[offset + 2] = UInt8(shifted); base[offset + 3] = 255
                }
            }
            let graphics = try #require(CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
                space: CGColorSpace(name: CGColorSpace.itur_709)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            graphics.interpolationQuality = .none
            graphics.draw(card, in: CGRect(x: 192, y: 52, width: 256, height: 256))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return url
    }

    // MARK: Reading frames

    /// BGRA rows, tight, top row first.
    struct Frame: Equatable {
        let width: Int, height: Int
        let bytes: [UInt8]
        func rgb(_ x: Int, _ y: Int) -> [Int] {
            let offset = 4 * (y * width + x)
            return [Int(bytes[offset + 2]), Int(bytes[offset + 1]), Int(bytes[offset])]
        }
    }

    static func frame(_ buffer: CVPixelBuffer) -> Frame {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        var bytes = [UInt8](repeating: 0, count: 4 * width * height)
        for row in 0..<height { for column in 0..<(4 * width) { bytes[4 * width * row + column] = base[stride * row + column] } }
        return Frame(width: width, height: height, bytes: bytes)
    }

    static func frame(_ image: CGImage) throws -> Frame {
        let data = try #require(image.dataProvider?.data as Data?)
        #expect(image.bytesPerRow == 4 * image.width && image.bitmapInfo.contains(.byteOrder32Little))
        return Frame(width: image.width, height: image.height, bytes: [UInt8](data))
    }

    /// The compositor's frames at `indices`, read as the exporter reads them, before the encoder.
    static func exportFrames(_ graph: RenderGraph, _ indices: [Int]) async throws -> [Int: Frame] {
        guard let composition = graph.composition.copy() as? AVComposition else { throw CocoaError(.fileReadUnknown) }
        let videoComposition = graph.videoComposition
        return try await MediaReadQueue.run {
            let reader = try AVAssetReader(asset: composition)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: composition.tracks(withMediaType: .video),
                                                             videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            output.videoComposition = videoComposition
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            defer { reader.cancelReading() }
            var frames: [Int: Frame] = [:]
            while frames.count < indices.count, let sample = MediaReadQueue.copyNext(output) {
                let index = Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds * 30).rounded())
                if indices.contains(index), let buffer = CMSampleBufferGetImageBuffer(sample) { frames[index] = frame(buffer) }
            }
            return frames
        }
    }

    /// `image` as float RGB, top row first.
    static func floats(_ image: CIImage) -> [Float] {
        var raw = [Float](repeating: 0, count: 4 * width * height)
        context.render(image, toBitmap: &raw, rowBytes: 16 * width, bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf, colorSpace: nil)
        return raw
    }

    // MARK: 11.2 The export seam

    /// Frames 0, 15 and 45 of the export are the reference chain on the same ungraded frame, `stillBeforeGrade`: P, L, A, T,
    /// the mix, then the vignette and grain at the frame's own pixels and frame index, within 1 everywhere.
    @Test(.timeLimit(.minutes(3))) func exportFramesAreTheReferenceChainOnTheUngradedFrame() async throws {
        let controls = try Self.warmPrint()
        let recipe = ClipGradeRecipe(controls: controls)
        #expect(recipe.primary != nil && recipe.tone?.master != nil && recipe.tone?.splitTone != nil && recipe.vignette > 0 && recipe.grain > 0)
        let graph = try await CompositionBuilder().build(Self.request(try await Self.clip(), controls: controls))
        let exported = try await Self.exportFrames(graph, [0, 15, 45])
        #expect(exported.keys.sorted() == [0, 15, 45])
        var previous: Frame?
        for n in [0, 15, 45] {
            let still = try await ClipStillFrame.capture(graph, renderedSeconds: Double(n) / 30)
            #expect(still.renderedTime.seconds * 30 == Double(n))
            let ungraded = Self.floats(try still.stillBeforeGrade())
            let frame = try #require(exported[n])
            let hash = ClipGrain.frameHash(UInt32(n))
            var worst = 0, off = 0
            for y in 0..<Self.height {
                for x in 0..<Self.width {
                    let offset = 4 * (y * Self.width + x)
                    let o = [Double(ungraded[offset]), Double(ungraded[offset + 1]), Double(ungraded[offset + 2])]
                    let expected = recipe.finish(recipe.apply(o), x: x, y: y, width: Self.width, height: Self.height, frameHash: hash, hole: nil)
                        .map(ClipGradeRecipe.byte)
                    let difference = zip(frame.rgb(x, y), expected).map { abs($0 - $1) }.max() ?? 0
                    worst = max(worst, difference)
                    if difference > 1 { off += 1 }
                }
            }
            #expect(worst <= 1 && off == 0, "frame \(n): worst \(worst), \(off) pixels off by more than 1")
            if let previous { #expect(previous != frame) }
            previous = frame
        }
    }

    /// Through the exporter, the MP4 decodes within codec tolerance of the compositor's frame.
    @Test(.timeLimit(.minutes(3))) func theExportedFileDecodesToTheCompositorsFrame() async throws {
        let controls = try Self.warmPrint()
        let render = Self.request(try await Self.clip(), controls: controls)
        let graph = try await CompositionBuilder().build(render)
        let expected = try #require(try await Self.exportFrames(graph, [15])[15])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-grade-export-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("graded.mp4")
        _ = try await AVExporter(appVersion: "0.1.0").export(ExportJob(render: render, outputURL: url)) { _ in }
        let frame = try await Self.decodedFrame(url, index: 15)
        var total = 0
        for index in frame.bytes.indices where index % 4 != 3 { total += abs(Int(frame.bytes[index]) - Int(expected.bytes[index])) }
        let mean = Double(total) / Double(3 * Self.width * Self.height)
        #expect(mean < 3, "mean difference \(mean)")
    }

    @Test(.timeLimit(.minutes(3))) func logOverrideMatchesThePreviewAndExportOfASyntheticGradient() async throws {
        let source = try await Self.clip()
        var render = Self.request(source, controls: nil)
        let key = try JSONProjectStore.contentKey(for: source)
        render.sourceContentKey = key
        let untreated = try await CompositionBuilder().build(render)
        render.recordingLogChoices[key] = "apple-log"
        let treated = try await CompositionBuilder().build(render)
        let preview = try await ClipStillFrame.capture(treated, renderedSeconds: 0.5)
        let frame = try Self.frame(try await preview.still(colorOf: nil))
        #expect(frame != (try #require(try await Self.exportFrames(untreated, [15])[15])))
        #expect(frame == (try #require(try await Self.exportFrames(treated, [15])[15])))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("normalized.mp4")
        _ = try await AVExporter(appVersion: "0.1.0").export(ExportJob(render: render, outputURL: url)) { _ in }
        let decoded = try await Self.decodedFrame(url, index: 15)
        var total = 0
        for index in decoded.bytes.indices where index % 4 != 3 { total += abs(Int(frame.bytes[index]) - Int(decoded.bytes[index])) }
        #expect(Double(total) / Double(3 * Self.width * Self.height) < 3)
    }

    /// Through the CLI, a project's grade reaches the render: the clip exported with a Fix decodes, above the captions,
    /// within codec tolerance of the Fix applied to the same clip exported as filmed.
    @Test(.timeLimit(.minutes(3))) func theCLIExportsTheClipsGrade() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await Self.clip()
        var fixed = ProjectClipControls(clipId: "a")
        fixed.colorGrade = ClipColorGrade(exposure: 40, temperature: -20)
        var decoded: [Frame] = []
        for (name, controls) in [("plain", nil), ("fixed", fixed)] as [(String, ProjectClipControls?)] {
            let project = try await Self.project(source: source, in: directory, name: name, controls: controls)
            let video = directory.appendingPathComponent("\(name).mp4")
            let result = try runCLI(["--open", project.path, "--clip", "a", "--aspect", "9:16", "--export", video.path, "--json", "--quiet"],
                                    directory: directory, timeout: 90)
            try #require(result.status == 0, "CLI exit \(result.status): \(result.stderr)")
            decoded.append(try await Self.decodedFrame(video, index: 15))
        }
        let (plain, graded) = (decoded[0], decoded[1])
        let recipe = ClipGradeRecipe(controls: fixed)
        var total = 0.0, count = 0
        for y in 0..<(plain.height / 3) {
            for x in 0..<plain.width {
                let expected = recipe.apply(plain.rgb(x, y).map { Double($0) / 255 }).map(ClipGradeRecipe.byte)
                let found = graded.rgb(x, y)
                for channel in 0..<3 { total += Double(abs(found[channel] - expected[channel])) }
                count += 3
            }
        }
        #expect(total / Double(count) < 3, "mean difference \(total / Double(count))")
        #expect(plain != graded)
    }

    /// Frame `index` of a video file, decoded.
    static func decodedFrame(_ url: URL, index: Int) async throws -> Frame {
        let file = AVURLAsset(url: url)
        let track = try #require(try await file.loadTracks(withMediaType: .video).first)
        return try await MediaReadQueue.run {
            let reader = try AVAssetReader(asset: file)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            defer { reader.cancelReading() }
            while let sample = MediaReadQueue.copyNext(output) {
                if Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds * 30).rounded()) == index, let buffer = CMSampleBufferGetImageBuffer(sample) {
                    return frame(buffer)
                }
            }
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    /// A saved project of the synthetic clip with one clip "a" over its eight words.
    static func project(source: URL, in directory: URL, name: String, controls: ProjectClipControls?) async throws -> URL {
        let texts = ["The", "look", "is", "the", "grade", "that", "you", "chose"]
        let words = texts.enumerated().map { index, text in
            TimedWord(id: "w\(index)", text: text, start: 0.1 + Double(index) * 0.22, end: 0.28 + Double(index) * 0.22)
        }
        let transcript = Transcript(words: words, durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
                                    rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
        let probe = try await AVMediaProbe().probe(source)
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        var project = Project(id: UUID().uuidString.lowercased(), createdAt: Date(), modifiedAt: Date(), savedBy: ProjectWriter(version: "9.8.7"),
            media: ProjectMedia(source: MediaReference(absolutePath: source.path,
                sizeBytes: try #require((attributes[.size] as? NSNumber)?.int64Value), durationSeconds: probe.durationSeconds,
                contentKey: try JSONProjectStore.contentKey(for: source), video: probe.video, audio: probe.audio)),
            transcript: transcript, edits: ProjectEdits(clips: [ClipRange(id: "a", startWordId: "w0", endWordId: "w7", title: "A")], activeClipId: "a"))
        if let controls {
            project = try ContextDemoProject.upgradeToV4(project)
            project.clipControls = [controls]
        }
        let url = directory.appendingPathComponent("\(name).voxclip")
        try await JSONProjectStore(appVersion: "9.8.7").save(project, to: url)
        return url
    }

    /// The cover is the export's frame of its time, grain included: at a time late in frame 15's interval the cover is frame
    /// 15, its picture and its grain, not frame 15's picture with frame 16's grain.
    @Test(.timeLimit(.minutes(3))) func theCoverIsTheExportFrameOfItsTime() async throws {
        let controls = try Self.warmPrint()
        #expect(ClipGradeRecipe(controls: controls).grain > 0)
        let graph = try await CompositionBuilder().build(Self.request(try await Self.clip(), controls: controls))
        let exported = try await Self.exportFrames(graph, [15])
        let expected = try #require(exported[15])
        let cover = try Self.redrawn(try await AVExporter(appVersion: "0.1.0").coverFrame(graph, seconds: 15.7 / 30))
        #expect(cover.width == expected.width && cover.height == expected.height)
        var worst = 0, off = 0
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                let difference = zip(cover.rgb(x, y), expected.rgb(x, y)).map { abs($0 - $1) }.max() ?? 0
                worst = max(worst, difference)
                if difference > 1 { off += 1 }
            }
        }
        #expect(worst <= 1 && off == 0, "cover against export frame 15: worst \(worst), \(off) pixels off by more than 1")
    }

    /// `image` drawn into tight BGRA rows in its own colour space, so the bytes are its own.
    static func redrawn(_ image: CGImage) throws -> Frame {
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.itur_709)!
        var bytes = [UInt8](repeating: 0, count: 4 * image.width * image.height)
        try bytes.withUnsafeMutableBytes { target in
            let graphics = try #require(CGContext(data: target.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: 4 * image.width, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            graphics.interpolationQuality = .none
            graphics.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Frame(width: image.width, height: image.height, bytes: bytes)
    }

    /// Amount 0 with no Fix is as filmed: the export takes the source-only path; a Fix alone, or a look above 0, doesn't.
    @Test func amountZeroWithoutAFixKeepsTheSourceOnlyPath() throws {
        let source = URL(fileURLWithPath: "/tmp/voxclip-grade-gate.mov")
        var controls = try Self.warmPrint()
        #expect(!AVExporter.canUseSourceOnlyVideo(Self.request(source, controls: controls)))
        controls.colorGrade?.amount = 0
        #expect(!AVExporter.canUseSourceOnlyVideo(Self.request(source, controls: controls)), "the Fix applies at amount 0")
        controls.colorGrade?.fix = .neutral
        #expect(controls.colorGrade != nil && !controls.changesPicture)
        #expect(AVExporter.canUseSourceOnlyVideo(Self.request(source, controls: controls)))
        var vignette = ProjectClipControls(clipId: "clip-main")
        vignette.colorGrade = ClipColorGrade(vignette: 30)
        #expect(vignette.changesPicture && !AVExporter.canUseSourceOnlyVideo(Self.request(source, controls: vignette)))
    }

    // MARK: 11.3 Stills equal the export

    /// Hover: a still with other controls is the export's frame with those controls, byte for byte; Compare (no colour
    /// state) is the as-filmed export's frame.
    @Test(.timeLimit(.minutes(3))) func stillsWithOtherControlsAreTheExportsFrames() async throws {
        let source = try await Self.clip()
        let controls = try Self.warmPrint()
        let graded = try await CompositionBuilder().build(Self.request(source, controls: controls))
        let plain = try await CompositionBuilder().build(Self.request(source, controls: nil))
        let still = try await ClipStillFrame.capture(plain, renderedSeconds: 15.2 / 30)
        #expect(still.renderedTime == CMTime(value: 15, timescale: 30) && still.size == CGSize(width: Self.width, height: Self.height))
        let hover = try Self.frame(try await still.still(colorOf: controls))
        #expect(hover == (try #require(try await Self.exportFrames(graded, [15])[15])))
        let gradedStill = try await ClipStillFrame.capture(graded, renderedSeconds: 0.5)
        let compare = try Self.frame(try await gradedStill.still(colorOf: nil))
        #expect(compare == (try #require(try await Self.exportFrames(plain, [15])[15])))
        #expect(compare != hover)
        let past = try await ClipStillFrame.capture(plain, renderedSeconds: 9)
        #expect(past.renderedTime == CMTime(value: 59, timescale: 30), "a time past the end takes the last frame")
    }

    /// Compare on a flipped, turned clip keeps the framing and drops only the colour: the export of the same flip and turn
    /// as filmed. A hover's controls lend only their colour, so the render's framing stays whatever they hold.
    @Test(.timeLimit(.minutes(3))) func compareOnAFramedClipIsTheFramedExportAsFilmed() async throws {
        let source = try await Self.clip()
        var framing = ProjectClipControls(clipId: "clip-main")
        framing.flipHorizontal = true
        framing.rotationDegrees = 90
        var graded = try Self.warmPrint()
        graded.flipHorizontal = true
        graded.rotationDegrees = 90
        let gradedGraph = try await CompositionBuilder().build(Self.request(source, controls: graded))
        let framedGraph = try await CompositionBuilder().build(Self.request(source, controls: framing))
        let plainGraph = try await CompositionBuilder().build(Self.request(source, controls: nil))
        let still = try await ClipStillFrame.capture(gradedGraph, renderedSeconds: 0.5)
        let compare = try Self.frame(try await still.still(colorOf: nil))
        let framedExport = try #require(try await Self.exportFrames(framedGraph, [15])[15])
        #expect(compare == framedExport)
        #expect(compare != (try #require(try await Self.exportFrames(plainGraph, [15])[15])), "the flip and turn stay")
        let framedStill = try await ClipStillFrame.capture(framedGraph, renderedSeconds: 0.5)
        let hover = try Self.frame(try await framedStill.still(colorOf: try Self.warmPrint()))
        #expect(hover == (try #require(try await Self.exportFrames(gradedGraph, [15])[15])))
    }

    /// A look's tile is the export's frame for that look, cropped to the face-anchor square: the same pixels before the
    /// finish, within 1, with the grain left out.
    @Test(.timeLimit(.minutes(3))) func aTileIsTheExportsFrameCroppedToTheAnchorSquare() async throws {
        let source = try await Self.clip()
        let still = try await ClipStillFrame.capture(try await CompositionBuilder().build(Self.request(source, controls: nil)), renderedSeconds: 0.5)
        let look = try Self.warmPrint(amount: 100, vignette: 0)
        var pictureOnly = look
        pictureOnly.colorGrade?.grain = 0
        let tile = try Self.frame(try still.tile(controls: look, center: (x: 0.5, y: 0.3), pixels: Self.width))
        let export = try Self.frame(try await still.still(colorOf: pictureOnly))
        #expect(tile.width == Self.width && tile.height == Self.width)
        // The square of side 360 centred 30% down a 640-high frame starts at row 12.
        var worst = 0
        for y in 0..<Self.width {
            for x in 0..<Self.width {
                worst = max(worst, zip(tile.rgb(x, y), export.rgb(x, y + 12)).map { abs($0 - $1) }.max() ?? 0)
            }
        }
        #expect(worst <= 1, "worst \(worst)")
        let grainy = try Self.frame(try await still.still(colorOf: look))
        #expect(grainy != export, "the export has the look's grain; the tile leaves it out")
    }

    /// At a real tile size (144 px, 2.5 times smaller here, up to 7.5 times on a 1080 p export) a tile is the export's
    /// pre-finish frame for that look, cropped to the face-anchor square and scaled by the compositor's own scaler, within 1;
    /// with a vignette, the tile is that square with F1 at the tile's own size, within 1.
    @Test(.timeLimit(.minutes(3))) func aTileAtItsOwnSizeIsTheExportsSquareScaledThenVignetted() async throws {
        let source = try await Self.clip()
        let still = try await ClipStillFrame.capture(try await CompositionBuilder().build(Self.request(source, controls: nil)), renderedSeconds: 0.5)
        let pixels = 144, center = (x: 0.5, y: 0.3)
        var flat = try Self.warmPrint(amount: 100, vignette: 0)
        flat.colorGrade?.grain = 0
        let export = try await still.still(colorOf: flat)
        let side = Double(Self.width)
        let square = CompositionFrameGeometry.centered(CGRect(x: 0, y: 0, width: side, height: side),
            in: CGRect(x: 0, y: 0, width: side, height: Double(Self.height)), x: center.x, y: center.y)
        let picture = CIImage(cgImage: export, options: [.colorSpace: NSNull()])
        let expected = try Self.frame(try ClipStillFrame.image(CompositionFrameGeometry.fill(picture, crop: square,
            output: CGSize(width: pixels, height: pixels)), size: CGSize(width: pixels, height: pixels)))
        let tile = try Self.frame(try still.tile(controls: try Self.warmPrint(amount: 100, vignette: 0), center: center, pixels: pixels))
        #expect(tile.width == pixels && tile.height == pixels)
        var worst = 0, off = 0
        for y in 0..<pixels {
            for x in 0..<pixels {
                let difference = zip(tile.rgb(x, y), expected.rgb(x, y)).map { abs($0 - $1) }.max() ?? 0
                worst = max(worst, difference)
                if difference > 1 { off += 1 }
            }
        }
        #expect(worst <= 1 && off == 0, "tile against the export's square: worst \(worst), \(off) pixels off by more than 1")
        let vignetted = try Self.warmPrint(amount: 100, vignette: 60, grain: 0)
        let recipe = ClipGradeRecipe(controls: vignetted)
        let dark = try Self.frame(try still.tile(controls: vignetted, center: center, pixels: pixels))
        worst = 0
        for y in 0..<pixels {
            for x in 0..<pixels {
                let value = recipe.finish(tile.rgb(x, y).map { Double($0) / 255 }, x: x, y: y, width: pixels, height: pixels, frameHash: 0, hole: nil)
                worst = max(worst, zip(dark.rgb(x, y), value.map(ClipGradeRecipe.byte)).map { abs($0 - $1) }.max() ?? 0)
            }
        }
        #expect(worst <= 1, "F1 at the tile's own size: worst \(worst)")
        #expect(dark.rgb(0, 0).reduce(0, +) < tile.rgb(0, 0).reduce(0, +), "the vignette darkens the corner")
    }
}
