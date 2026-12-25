@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

/// `check`'s text-over-face note on the finished geometry, through the export's compositor: a two-second video of an approved
/// example photo (a fictional person) with two titles, the first over the face and the second in the hair.
extension HeavyMediaTests {
    /// The photo as a 2 s, 30 fps H.264 movie at its own 960 × 540, so the check reads a recording as it would.
    static func photoMovie(_ name: String, in directory: URL) async throws -> URL {
        let card = try TextOverFaceVisionTests.photo(name)
        let (width, height) = (card.width, card.height)
        let url = directory.appendingPathComponent("\(name).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoColorPropertiesKey: MediaSupport.colorProperties,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000, AVVideoMaxKeyFrameIntervalKey: 30]])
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
            let graphics = try #require(CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            graphics.draw(card, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return url
    }

    /// The first title sits in the middle of the frame, over the mouth; the second at the top, in the hair. Only the first
    /// is noted, at its first sampled time, with the move to the bottom that clears the face.
    @Test(.timeLimit(.minutes(3)))
    func theCheckNotesTheTitleOverTheFaceAndNotTheOneInTheHair() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await Self.photoMovie("face-a.jpg", in: directory)
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 96_000, kept: [MediaInterval(startSample: 0, endSample: 96_000)])
        var request = RenderRequest(sourceURL: source, plan: plan, output: OutputSpec(size: PixelSize(width: 960, height: 540), fps: 30, videoBitrate: 8_000_000))
        request.effects = ClipEffectsRenderInput(effects: [
            ClipEffect(id: "fx-title-1", clipId: "a", kind: .title, start: 0, end: 1, text: "Over the face", position: .center),
            ClipEffect(id: "fx-title-2", clipId: "a", kind: .title, start: 1, end: 2, text: "In the hair", position: .top),
        ], soundURLs: [:])
        let rendered = Mutex(0)
        let lines = try await TextOverFaceCheck.lines(project: try Self.checkProject(), clipID: "a") { [request] _, _ in
            rendered.withLock { $0 += 1 }
            return request
        }
        #expect(rendered.withLock { $0 } == 1)
        #expect(lines == [TimelineCheck.Line(rule: "text_over_face", severity: .note, text: "The title “Over the face” covers the face at 0:00.",
                                             fix: "Move the title down")])
    }

    /// A clip with no text on screen never builds a render, and its check answers as before.
    @Test func aClipWithoutTextNeverRenders() async throws {
        var project = try Self.checkProject()
        project.captions.styleId = "off"
        project.clipEffects = []
        let rendered = Mutex(0)
        let checked = await MediaTimelineCheck.run(project: project, clipID: "a", names: [], shared: nil, projectURL: nil) { _, _ in
            rendered.withLock { $0 += 1 }
            throw CancellationError()
        }
        #expect(rendered.withLock { $0 } == 0)
        #expect(checked == HarnessTools.timelineCheck(project: project, clipID: "a", names: [], shared: nil, projectURL: nil))
        project.clipEffects = [ClipEffect(id: "fx-title-1", clipId: "a", kind: .title, start: 0, end: 1, text: "A title")]
        _ = await MediaTimelineCheck.run(project: project, clipID: "a", names: [], shared: nil, projectURL: nil) { _, _ in
            rendered.withLock { $0 += 1 }
            throw CancellationError()
        }
        #expect(rendered.withLock { $0 } == 1)
    }

    /// A small project with clip "a" over seven words, for the check's project-level rules.
    static func checkProject() throws -> Project {
        let words = (0..<7).map { TimedWord(id: "w\($0)", text: "word", start: 0.1 + Double($0) * 0.25, end: 0.3 + Double($0) * 0.25) }
        let transcript = Transcript(words: words, durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
                                    rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
        let project = Project(id: "7e470fac-0000-4000-8000-000000000001", createdAt: Date(timeIntervalSince1970: 0), modifiedAt: Date(timeIntervalSince1970: 0),
            savedBy: ProjectWriter(version: "9.8.7"),
            media: ProjectMedia(source: MediaReference(absolutePath: "/nonexistent/face.mov", sizeBytes: 1, durationSeconds: 2,
                                                       contentKey: String(repeating: "a", count: 64))),
            transcript: transcript, edits: ProjectEdits(clips: [ClipRange(id: "a", startWordId: "w0", endWordId: "w6", title: "A")], activeClipId: "a"))
        return try ContextDemoProject.upgradeToV4(project)
    }
}
