import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import VoxClipCore
@testable import VoxClipMedia

/// Review 2c, finding 5, through the real exporter: a project with the creator's own picture over a clip with a
/// black-and-white look and a centred 1.25x zoom is saved, reopened by the CLI and exported. The exported frame shows the
/// whole picture in its colours, both edge bands included.
extension HeavyMediaTests {
@Test(.timeLimit(.minutes(3)))
func theOwnPictureExportsOverTheLookAndTheZoomAfterSaveAndReopen() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let data = directory.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    let source = try await NativeMediaFixtures.shared.file()
    let texts = ["The", "chart", "shows", "revenue", "rising", "every", "month"]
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
        transcript: transcript, edits: ProjectEdits(clips: [ClipRange(id: "a", startWordId: "w0", endWordId: "w6", title: "A")], activeClipId: "a"))
    project = try ContextDemoProject.upgradeToV4(project)
    project.clipControls = [ProjectClipControls(clipId: "a", look: .bw)]
    project.motionCues = [MotionCue(id: "zoom", clipID: "a", sourceStart: 0.1, sourceEnd: 1.6,
                                    keyframes: [.init(progress: 0, scale: 1.25), .init(progress: 1, scale: 1.25)])]

    // A chart: a green band down the outer tenth on the left, red, blue, and a white band down the right tenth.
    let width = 1280, height = 720
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    for (start, end, red, green, blue) in [(0.0, 0.1, 0.0, 0.8, 0.0), (0.1, 0.5, 0.9, 0.1, 0.1), (0.5, 0.9, 0.1, 0.1, 0.9), (0.9, 1.0, 1.0, 1.0, 1.0)] {
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: Double(width) * start, y: 0, width: Double(width) * (end - start), height: Double(height)))
    }
    let chart = directory.appendingPathComponent("chart.png")
    let destination = try #require(CGImageDestinationCreateWithURL(chart as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(destination))

    // Placed as the panel places it: the still in the CLI's own data folder, over 0.3 to 1.3 seconds of the narration.
    let draft = try await IllustrativeCutawayAssets(root: data).preparePicture(IllustrativeCutawayAssets.readImage(at: chart),
        projectID: project.id, reviewID: UUID(), duration: 30)
    let full = try RenderCallerInputs.timeline(project: project)
    let placement = ContextDemoPlacement(id: "chart", assetId: draft.asset.id, source: TimeRange(start: 0, end: 1), editedStartSeconds: 0.3)
    let empty = try ContextDemoDocument(project: project, planId: UUID().uuidString, timeline: full)
    let document = try empty.placing(asset: draft.asset, placement: placement, expectedRevision: empty.revision)
    project = try ContextDemoProject.setting(document, in: project, timeline: full)
    let input = directory.appendingPathComponent("take.voxclip")
    try await JSONProjectStore(appVersion: "9.8.7").save(project, to: input)
    let reopened = try JSONProjectStore.decode(Data(contentsOf: input))
    #expect(reopened.contextDemo?.placements == [placement])

    let video = directory.appendingPathComponent("chart.mp4")
    let result = try runCLI(["--open", input.path, "--clip", "a", "--export", video.path, "--json", "--quiet"], directory: directory, timeout: 60)
    try #require(result.status == 0, "CLI exit \(result.status): \(result.stderr)")
    let scope = try RenderCallerInputs.contextDemoScope(project: reopened, clipID: "a").scope
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let image = try generator.copyCGImage(at: CMTime(seconds: 0.8 - scope.start, preferredTimescale: 600), actualTime: nil)
    var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
    pixels.withUnsafeMutableBytes { buffer in
        let drawing = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        drawing.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    let fit = ContextDemoOwnPicture.fit(pictureWidth: Double(draft.asset.pixelWidth), pictureHeight: Double(draft.asset.pixelHeight),
                                        outputWidth: Double(image.width), outputHeight: Double(image.height))
    func rgb(_ across: Double) -> (Int, Int, Int) {
        let x = min(image.width - 1, Int(fit.x + fit.width * across)), y = min(image.height - 1, Int(fit.y + fit.height / 2))
        let offset = (y * image.width + x) * 4
        return (Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]))
    }
    let left = rgb(0.05), red = rgb(0.3), right = rgb(0.95)
    #expect(left.1 > 120 && left.0 < 90 && left.2 < 90, "left band \(left)")
    #expect(red.0 > 150 && red.1 < 90 && red.2 < 90, "red band \(red)")
    #expect(right.0 > 190 && right.1 > 190 && right.2 > 190, "right band \(right)")
}
}
