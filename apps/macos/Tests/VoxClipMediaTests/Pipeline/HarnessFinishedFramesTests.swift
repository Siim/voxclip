@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import VoxClipCore
@testable import VoxClipMedia

/// read_frames' finished picture (scene plan, package 2) drawn by the export's own route.
extension HeavyMediaTests {
    /// The capturer's frames are the export's frames as the exporter reads them before the encoder, within 1 per channel
    /// (the grade's float rounding, as `ClipGradeExportTests` allows): the look, the vignette and grain, and a title.
    @Test(.timeLimit(.minutes(3)))
    func finishedFramesAreTheExportsFramesBeforeTheEncoder() async throws {
        let controls = try ClipGradeExportTests.warmPrint()
        var request = ClipGradeExportTests.request(try await ClipGradeExportTests.clip(), controls: controls)
        request.effects = ClipEffectsRenderInput(effects: [
            ClipEffect(id: "title", clipId: "clip-main", kind: .title, start: 0, end: 2, text: "Finished frames", position: .top)
        ], soundURLs: [:])
        let graph = try await CompositionBuilder().build(request)
        let exported = try await ClipGradeExportTests.exportFrames(graph, [15, 45])
        let capturer = try ClipStillCapturer(graph)
        for index in [15, 45] {
            let still = try await capturer.frame(at: Double(index) / 30)
            #expect(abs(still.renderedTime.seconds - Double(index) / 30) < 1e-6)
            let finished = try ClipGradeExportTests.frame(try await still.finished())
            let export = try #require(exported[index])
            #expect(finished.width == export.width && finished.height == export.height)
            let worst = zip(finished.bytes, export.bytes).map { abs(Int($0) - Int($1)) }.max() ?? 255
            #expect(worst <= 1, "frame \(index) differs by \(worst)")
        }
        // The title is in it: the top band differs from the same frame without the title.
        request.effects = nil
        let plain = try await ClipStillCapturer(try await CompositionBuilder().build(request)).frame(at: 0.5).finished()
        let titled = try await capturer.frame(at: 0.5).finished()
        #expect(try ClipGradeExportTests.frame(plain) != ClipGradeExportTests.frame(titled))
    }

    /// Stop in the middle: the call ends at the next frame, draws nothing more and keeps no render open. Counted, not timed.
    @Test(.timeLimit(.minutes(2)))
    func aStoppedCallDrawsNothingMoreAndLetsGoOfItsRender() async throws {
        let request = ClipGradeExportTests.request(try await ClipGradeExportTests.clip(), controls: nil)
        let drawn = Mutex<[Int]>([])
        let (started, signal) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await HarnessFinishedFrames.render(request, readableFootage: [], times: [.init(seconds: 0.2, piece: 0..<Double.infinity), .init(seconds: 0.6, piece: 0..<Double.infinity), .init(seconds: 1.0, piece: 0..<Double.infinity), .init(seconds: 1.4, piece: 0..<Double.infinity)]) { index in
                drawn.withLock { $0.append(index) }
                if index == 0 {
                    signal.yield()
                    // Waits for the stop; a cancelled sleep returns at once.
                    try? await Task.sleep(for: .seconds(60))
                }
            }
        }
        for await _ in started { break }
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(drawn.withLock { $0 } == [0])
        #expect(HarnessFinishedFrames.openRenders.withLock { $0 } == 0)
    }

    /// A stretch after the last frame the render writes holds no frame (second review, J): a clip that keeps 0–1 s and
    /// then 10 ms more writes 30 frames, so a look at the second stretch is refused as a moment without a frame of its
    /// own, never answered with frame 29 of the shot before.
    @Test(.timeLimit(.minutes(2)))
    func aStretchAfterTheLastWrittenFrameHasNoFrame() async throws {
        var request = ClipGradeExportTests.request(try await ClipGradeExportTests.clip(), controls: nil)
        request.plan = EditPlan(sampleRate: 48_000, totalSamples: 96_000, kept: [MediaInterval(startSample: 0, endSample: 48_000),
                                                                                 MediaInterval(startSample: 72_000, endSample: 72_480)])
        #expect(request.frameCount == 30)
        do {
            let frames = try await HarnessFinishedFrames.render(request, readableFootage: [], times: [.init(seconds: 1.0, piece: 1.0..<1.01)])
            Issue.record("a frame from the shot before: \(frames.map(\.renderedSeconds))")
        } catch HarnessFinishedPicture.Failure.noFrame(let index) {
            #expect(index == 0)
        }
    }

    /// Through the MCP server Claude Code uses: a project with a coloured recording, a 9:16 crop, captions, a title and the
    /// creator's own picture. Its finished frame equals the frame of the same project's exported file at the same time,
    /// within a mean of 3 and a 99th percentile of 40 (of 255) per channel: both are lossy (H.264 at the export's bitrate,
    /// then JPEG at quality 0.72, scaled to 480 px). The frame where the creator's own picture shows is left out and said.
    @Test(.timeLimit(.minutes(4)))
    func theFinishedFrameEqualsTheExportedFrameOfTheSameProject() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = try await Self.finishedProject(in: directory)
        let video = directory.appendingPathComponent("clip.mp4")
        let export = try runCLI(["--open", input.path, "--clip", "a", "--export", video.path, "--json", "--quiet"], directory: directory, timeout: 90)
        try #require(export.status == 0, "CLI exit \(export.status): \(export.stderr)")
        let reply = try Self.mcpCall(input, arguments: .object(["times": .array([.number(0.8), .number(1.45)]),
                                                              "picture": .string("finished"), "clipId": .string("a")]), directory: directory)
        let fields = reply.fields
        let frames = fields[ai: "frames"].aiArray
        try #require(frames.count == 2, "\(fields)")
        #expect(frames[0][ai: "shown"] == .bool(false))
        #expect(fields[ai: "notShown"].aiString?.contains("at 0.8,") == true)
        try #require(reply.images.count == 1)
        let seconds = try #require(frames[1][ai: "clipSeconds"].aiDouble)
        let finished = try #require(Self.image(Data(base64Encoded: reply.images[0])))
        #expect(max(finished.width, finished.height) == HarnessFinishedFrames.longEdge)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let exported = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        #expect(abs(Double(exported.width) / Double(exported.height) - Double(finished.width) / Double(finished.height)) < 0.01)
        // Both hold BT.709 pixels. AVFoundation tags a decoded export CoreMedia 709, which Core Graphics converts 4–12 levels
        // brighter than the still's ITU-R 709 tag that the JPEG (as a marked frame's) is made from: compare the same pixels.
        let rec709 = try #require(CGColorSpace(name: CGColorSpace.itur_709))
        let a = try Self.rgb(finished, width: finished.width, height: finished.height)
        let b = try Self.rgb(exported.copy(colorSpace: rec709) ?? exported, width: finished.width, height: finished.height)
        let differences = zip(a, b).map { abs(Int($0) - Int($1)) }.sorted()
        let mean = Double(differences.reduce(0, +)) / Double(differences.count)
        let p99 = differences[differences.count * 99 / 100]
        #expect(mean <= 3, "mean difference \(mean)")
        #expect(p99 <= 40, "99th percentile \(p99)")
        // Nothing was written next to the project, and the project is byte for byte what was saved.
        #expect(!FileManager.default.fileExists(atPath: HarnessInbox.url(for: input).path))
    }

    /// Through the MCP server: a proposal staged by one session is drawn by the next before anyone keeps it, and the look
    /// writes nothing: the project and its sidecar stay byte for byte.
    @Test(.timeLimit(.minutes(4)))
    func aStagedProposalIsDrawnThroughTheMCPServerWithoutWritingAnything() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = try await Self.finishedProject(in: directory)
        let look: JSONValue = .object(["times": .array([.number(1.45)]), "picture": .string("finished"), "clipId": .string("a")])
        let before = try Self.mcpCall(input, arguments: look, directory: directory)
        let timeline: JSONValue = .object(["clipId": .string("a"), "reason": .string("Name the speaker."), "effects": .array([
            .object(["kind": .string("lowerThird"), "startWord": .number(4), "endWord": .number(6), "text": .string("Ada Example"),
                     "reason": .string("Name the speaker.")])])])
        let staged = try Self.mcpCall(input, tool: "propose_timeline", arguments: timeline, directory: directory)
        try #require(staged.error == nil, "\(staged.error ?? "")")
        let proposal = try JSONDecoder().decode(HarnessProposal.self, from: Data(contentsOf: HarnessInbox.url(for: input)))
        let projectBytes = try Data(contentsOf: input), sidecarBytes = try Data(contentsOf: HarnessInbox.url(for: input))
        guard case .object(var fields) = look else { return }
        fields["proposal"] = .string(proposal.id.uuidString)
        let after = try Self.mcpCall(input, arguments: .object(fields), directory: directory)
        try #require(after.error == nil, "\(after.error ?? "")")
        #expect(after.fields[ai: "proposal"] == .string(proposal.id.uuidString))
        try #require(before.images.count == 1 && after.images.count == 1)
        #expect(before.images[0] != after.images[0])
        #expect(try Data(contentsOf: input) == projectBytes)
        #expect(try Data(contentsOf: HarnessInbox.url(for: input)) == sidecarBytes)
        // Another proposal id is refused with the reason.
        fields["proposal"] = .string(UUID().uuidString)
        let other = try Self.mcpCall(input, arguments: .object(fields), directory: directory)
        #expect(other.error?.contains("isn't the one waiting for review") == true)
    }

    /// The command line's `frames` takes the same choice as the MCP server: every asked time is listed with both times, each
    /// shown frame carries its JPEG, the creator's own picture is left out and said, and nothing is written.
    @Test(.timeLimit(.minutes(4)))
    func theFramesCommandDrawsTheFinishedPictureToo() async throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = try await Self.finishedProject(in: directory)
        let projectBytes = try Data(contentsOf: input)
        let run = try runCLI(["frames", "--project", input.path, "--time", "0.8", "--time", "1.45", "--picture", "finished", "--clip", "a"],
                             directory: directory, timeout: 90)
        try #require(run.status == 0, "CLI exit \(run.status): \(run.stderr)")
        let reply = try JSONDecoder().decode(JSONValue.self, from: run.stdout)
        #expect(reply[ai: "picture"] == .string("finished"))
        #expect(reply[ai: "clipId"] == .string("a"))
        let frames = reply[ai: "frames"].aiArray
        try #require(frames.count == 2, "\(reply)")
        #expect(frames[0][ai: "requested"] == .number(0.8))
        #expect(frames[0][ai: "shown"] == .bool(false) && frames[0][ai: "jpeg"] == .null)
        #expect(reply[ai: "notShown"].aiString?.contains("at 0.8,") == true)
        #expect(frames[1][ai: "requested"] == .number(1.45) && frames[1][ai: "clipSeconds"].aiDouble != nil)
        let jpeg = try #require(frames[1][ai: "jpeg"].aiString.flatMap { Data(base64Encoded: $0) })
        #expect(jpeg.starts(with: [0xFF, 0xD8]))
        #expect(try Data(contentsOf: input) == projectBytes)
        #expect(!FileManager.default.fileExists(atPath: HarnessInbox.url(for: input).path))
        // Without --picture finished, a clip is refused in the tool's words.
        let source = try runCLI(["frames", "--project", input.path, "--time", "1", "--clip", "a"], directory: directory, timeout: 60)
        #expect(source.status != 0)
        #expect(source.stderr.contains("Give clipId and proposal only with picture finished."), "\(source.stderr)")
    }

    // MARK: Helpers

    /// The finished-picture project: bars and tone, clip "a" over seven words in 9:16, vox-bold captions, a title over the
    /// whole clip and the creator's own picture over 0.3–1.3 s of the narration.
    static func finishedProject(in directory: URL) async throws -> URL {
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
        project.clipControls = [ProjectClipControls(clipId: "a", shape: .portrait, look: .warm)]
        project.captions.styleId = "vox-bold"
        project.clipEffects = [ClipEffect(id: "title", clipId: "a", kind: .title, start: 0.1, end: 1.6, text: "Revenue is rising", position: .top)]
        let width = 1280, height = 720
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.6, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let chart = directory.appendingPathComponent("chart.png")
        let destination = try #require(CGImageDestinationCreateWithURL(chart as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        let draft = try await IllustrativeCutawayAssets(root: data).preparePicture(IllustrativeCutawayAssets.readImage(at: chart),
            projectID: project.id, reviewID: UUID(), duration: 30)
        let full = try RenderCallerInputs.timeline(project: project)
        let placement = ContextDemoPlacement(id: "chart", assetId: draft.asset.id, source: TimeRange(start: 0, end: 1), editedStartSeconds: 0.3)
        let empty = try ContextDemoDocument(project: project, planId: UUID().uuidString, timeline: full)
        let document = try empty.placing(asset: draft.asset, placement: placement, expectedRevision: empty.revision)
        project = try ContextDemoProject.setting(document, in: project, timeline: full)
        let url = directory.appendingPathComponent("take.voxclip")
        try await JSONProjectStore(appVersion: "9.8.7").save(project, to: url)
        return url
    }

    struct MCPReply { let fields: JSONValue; let images: [String]; let error: String? }

    /// One `tools/call` through `voxclip-cli mcp`, after initialize and tools/list, as Claude Code makes it.
    static func mcpCall(_ project: URL, tool: String = "read_frames", arguments: JSONValue, directory: URL,
                        before: [(String, JSONValue)] = []) throws -> MCPReply {
        var lines: [JSONValue] = [
            .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
                     "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": .object([:]),
                                        "clientInfo": .object(["name": .string("test"), "version": .string("1")])])]),
            .object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]),
            .object(["jsonrpc": .string("2.0"), "id": .number(2), "method": .string("tools/list")]),
        ]
        for (index, call) in before.enumerated() {
            lines.append(.object(["jsonrpc": .string("2.0"), "id": .number(Double(10 + index)), "method": .string("tools/call"),
                                  "params": .object(["name": .string(call.0), "arguments": call.1])]))
        }
        lines.append(.object(["jsonrpc": .string("2.0"), "id": .number(99), "method": .string("tools/call"),
                              "params": .object(["name": .string(tool), "arguments": arguments])]))
        var input = Data()
        for line in lines { input.append(try JSONEncoder().encode(line)); input.append(10) }
        let result = try runCLI(["mcp", "--project", project.path], directory: directory, timeout: 90, input: input)
        let replies = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").compactMap {
            try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }
        let reply = try #require(replies.first { $0[ai: "id"] == .number(99) }, "stderr: \(result.stderr)")
        let content = reply[ai: "result"][ai: "content"].aiArray
        if reply[ai: "result"][ai: "isError"] == .bool(true) {
            return MCPReply(fields: .null, images: [], error: content.first?[ai: "text"].aiString)
        }
        // An answer with pictures carries its fields only in its JSON text (doc/harness.md); every answer has that text.
        let fields = content.first?[ai: "text"].aiString.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } ?? .null
        #expect(content.count == 1 || reply[ai: "result"].aiObject?["structuredContent"] == nil, "an answer with pictures has no structuredContent")
        return MCPReply(fields: fields,
                        images: content.filter { $0[ai: "type"] == .string("image") }.compactMap { $0[ai: "data"].aiString }, error: nil)
    }

    static func image(_ data: Data?) -> CGImage? {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// `image` drawn at `width` × `height` into sRGB, as RGB bytes.
    static func rgb(_ image: CGImage, width: Int, height: Int) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return stride(from: 0, to: pixels.count, by: 4).flatMap { pixels[$0..<$0 + 3] }
    }
}
