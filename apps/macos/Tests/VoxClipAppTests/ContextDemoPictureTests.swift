#if DEBUG
import AppKit
import AVFoundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// The creator's own picture in Context demo (spec/context-demo.md, "Your own picture"): chosen as a file, turned into the
/// same verified silent still that generated illustrations use, placed with one Undo step, never called generated, and shown
/// whole in 16:9, 9:16 and 1:1 through the one compositor.
@MainActor
@Suite("Your own picture in Context demo", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), .offlineFixtures)
struct ContextDemoPictureTests {
    private func editor(media: URL? = nil) async throws -> (EditorModel, UndoManager) {
        _ = NSApplication.shared
        let app = AppModel()
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/projects/interview-take.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        if let media {
            project.media.source.absolutePath = media.path
            project.media.source.contentKey = try JSONProjectStore.contentKey(for: media)
            project.media.source.sizeBytes = Int64(try #require(media.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        }
        await app.shell.attachForTesting(VoxClipDocument(project: project, demo: true), selection: .fullTake)
        let model = try #require(app.shell.editor)
        model.mediaResolved = true
        model.refresh()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        // CI points VOXCLIP_DATA_DIR at a folder no step creates; the pictures written here need it.
        try FileManager.default.createDirectory(at: model.app.locations.root, withIntermediateDirectories: true)
        return (model, undo)
    }

    /// A chart-like test picture: green, red, blue and white bands from left to right, so a pixel says how much of the width shows.
    private func picture(at url: URL, width: Int, height: Int) throws {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let bands: [(Double, Double, CGFloat, CGFloat, CGFloat)] = [(0, 0.1, 0, 0.8, 0), (0.1, 0.5, 0.9, 0.1, 0.1),
                                                                     (0.5, 0.9, 0.1, 0.1, 0.9), (0.9, 1, 1, 1, 1)]
        for (start, end, red, green, blue) in bands {
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: Double(width) * start, y: 0, width: Double(width) * (end - start), height: Double(height)))
        }
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    private func transaction(_ undo: UndoManager, _ edit: () -> Bool) -> Bool {
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        return edit()
    }

    /// Waits for the still, bounded to 60 seconds.
    private func waitForResult(_ session: ContextDemoSession) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while session.phase == .preparing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.phase == .result, "\(session.message ?? "no message")")
    }

    private func frame(_ graph: RenderGraph, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: graph.composition)
        generator.videoComposition = graph.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: seconds, preferredTimescale: 48_000)
        return try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, error in
                if result == .succeeded, let image { continuation.resume(returning: image) }
                else { continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile)) }
            }
        }
    }

    /// RGB at output pixel (x, y), top-left origin.
    private func rgb(_ image: CGImage, x: Double, y: Double) throws -> (Int, Int, Int) {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let column = min(image.width - 1, max(0, Int(x))), row = min(image.height - 1, max(0, Int(y)))
        let offset = (row * image.width + column) * 4
        return (Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]))
    }

    @Test func aRetinaWidePictureScalesDownPlacesWholeWithOneUndoStepAndIsNeverCalledGenerated() async throws {
        let source = try SharedResources.locate().root.appendingPathComponent("fixtures/media/fillers-chirp.mp4")
        let (model, undo) = try await editor(media: source)
        defer { model.close() }
        let root = model.app.locations.root
        let file = root.appendingPathComponent("chart-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        // Wider than the 2,048 pixels the generated-illustration route accepts: that route refuses it.
        try picture(at: file, width: 3000, height: 1500)
        let bytes = try IllustrativeCutawayAssets.readImage(at: file)
        await #expect(throws: IllustrativeCutawayAssetError.invalidImage) {
            _ = try await IllustrativeCutawayAssets(root: root).prepare(bytes, projectID: model.project.id, reviewID: UUID(), duration: 1)
        }
        let backend = ContextDemoRecordingProbe()
        let permissions = ContextDemoPermissionProbe()
        let session = ContextDemoSession(model: model, backend: backend, permissions: permissions)
        model.contextDemoSession = session
        model.playhead = 0.5
        session.chooseStartingPoint(.picture)
        #expect(session.startingPoint == .picture && session.usesPicture)
        #expect(!session.showsReview && !session.canReview && session.canChoosePicture)
        #expect(session.inputReason?.contains("PNG, JPEG or HEIF") == true)
        session.setCaptureSeconds(1)
        session.choosePicture(file)
        try await waitForResult(session)
        // Nothing is reviewed, recorded or asked: the still is made locally from the chosen file.
        #expect(backend.prepared.isEmpty && backend.started.isEmpty && permissions.requests.isEmpty)
        let asset = try #require(session.recordedAsset)
        #expect(asset.target == ContextDemoOwnPicture.target)
        #expect(!IllustrativeCutawayAssets.isGenerated(asset))
        #expect((asset.pixelWidth, asset.pixelHeight) == (1920, 960))
        #expect(asset.durationSeconds <= 30 && asset.durationSeconds >= 29.9)
        #expect(session.showsPicture && session.canApply)
        let rate = try #require(session.document?.narration.sampleRate)
        #expect(session.trimStart == 0 && abs(session.trimEnd - 1) <= 1 / rate)
        let full = try RenderCallerInputs.timeline(project: model.project)
        let position = full.mapTime(try #require(model.renderTimeline).sourceTime(0.5))
        #expect(abs(session.editedStart - position) <= 1 / rate)
        let still = AVURLAsset(url: try #require(session.previewURL))
        #expect(try await still.loadTracks(withMediaType: .audio).isEmpty)
        #expect(try await still.loadTracks(withMediaType: .video).count == 1)
        // A longer length keeps the chosen picture: only how long it shows changes.
        session.setCaptureSeconds(2)
        #expect(session.recordedAsset == asset && abs(session.trimEnd - 2) <= 1 / rate)
        session.setCaptureSeconds(1)

        let original = model.project
        #expect(transaction(undo) { session.apply() })
        let placed = try #require(model.contextDemoDocument)
        let placement = try #require(placed.placements.first)
        #expect(placed.assets.map(\.target) == [ContextDemoOwnPicture.target])
        #expect(abs(placement.editedStartSeconds - position) <= 1 / rate && abs(placement.source.end - 1) <= 1 / rate)
        #expect(session.message?.contains("Picture placed") == true)
        #expect(model.project.transcript == original.transcript && model.project.media == original.media)
        // Listed with the placed demonstrations, never in the Generated illustration section.
        #expect(IllustrativeCutawaySession(model: model).placed.isEmpty)
        #expect(placed.assets.allSatisfy { !IllustrativeCutawayAssets.isGenerated($0) })

        // The one compositor shows the whole picture in each shape: both outer bands, bars where it doesn't reach.
        guard case .legacy(let plan) = full else { Issue.record("Expected the fixture to use the legacy timeline"); return }
        let inside = placement.editedStartSeconds + 0.5
        for (width, height) in [(320, 180), (180, 320), (240, 240)] {
            let request = RenderRequest(sourceURL: source, plan: plan,
                output: OutputSpec(size: PixelSize(width: width, height: height), fps: 30, videoBitrate: 2_000_000), forPreview: true)
            let graph = try await CompositionBuilder().build(RenderCallerInputs.prepare(request, project: model.project, clipID: nil, dataRoot: root))
            let image = try await frame(graph, at: inside)
            let fit = ContextDemoOwnPicture.fit(pictureWidth: 1920, pictureHeight: 960, outputWidth: Double(width), outputHeight: Double(height))
            let middle = fit.y + fit.height / 2
            let left = try rgb(image, x: fit.x + fit.width * 0.05, y: middle)
            let right = try rgb(image, x: fit.x + fit.width * 0.95, y: middle)
            #expect(left.1 > 120 && left.0 < 90 && left.2 < 90, "\(width)×\(height) left band \(left)")
            #expect(right.0 > 190 && right.1 > 190 && right.2 > 190, "\(width)×\(height) right band \(right)")
            let bar = try rgb(image, x: Double(width) / 2, y: fit.y / 2)
            #expect(bar.0 < 40 && bar.1 < 40 && bar.2 < 40, "\(width)×\(height) bar \(bar)")
        }

        undo.undo()
        #expect(model.contextDemoDocument == nil)
        undo.redo()
        #expect(model.contextDemoDocument == placed)
    }

    @Test func aChosenPictureIsRemovedUnlessPlacedAndABadFileSaysWhy() async throws {
        let (model, _) = try await editor()
        defer { model.close() }
        let root = model.app.locations.root
        let file = root.appendingPathComponent("photo-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try picture(at: file, width: 640, height: 480)
        let session = ContextDemoSession(model: model, backend: ContextDemoRecordingProbe(), permissions: ContextDemoPermissionProbe())
        model.contextDemoSession = session
        // Dropping a picture on any starting point switches to Image file.
        #expect(session.startingPoint == .webPage)
        session.choosePicture(file)
        #expect(session.startingPoint == .picture && session.pictureName == file.lastPathComponent)
        try await waitForResult(session)
        let draft = try #require(session.previewURL)
        #expect(FileManager.default.fileExists(atPath: draft.path))
        session.chooseStartingPoint(.webPage)
        #expect(!FileManager.default.fileExists(atPath: draft.path))
        #expect(session.recordedAsset == nil && session.pictureName == nil && model.contextDemoDocument == nil)

        session.choosePicture(file)
        try await waitForResult(session)
        let closing = try #require(session.previewURL)
        session.close()
        #expect(!FileManager.default.fileExists(atPath: closing.path))

        let invalid = root.appendingPathComponent("not-a-picture-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: invalid) }
        try Data("not an image".utf8).write(to: invalid)
        let retry = ContextDemoSession(model: model, backend: ContextDemoRecordingProbe(), permissions: ContextDemoPermissionProbe())
        retry.choosePicture(invalid)
        let deadline = ContinuousClock.now + .seconds(60)
        while retry.phase == .preparing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(retry.phase == .failed)
        #expect(retry.message?.contains("Couldn’t use this picture") == true)
        #expect(model.contextDemoDocument == nil)
    }
}
#endif
