@preconcurrency import AVFoundation
import CoreImage
import Foundation
import PersonMaskTestSupport
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// A scene in a render (scene plan 4b, step 3): preview stills and the export's frames are the same picture, the person
/// stands in front of `behind` wherever the camera moves, an export is complete or fails, and a clip without a scene
/// costs nothing. The recording is made from an approved generated photo (shared/fixtures/person-mask), never footage.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
struct SceneCompositeTests {
    static let size = PixelSize(width: 540, height: 960)
    static let contentKey = String(repeating: "5", count: 64)

    /// The recording, the data folder and the stored page, made once per test process and shared, so the scene is drawn
    /// and masked once.
    actor Shared {
        static let one = Shared()
        private var made: Task<(video: URL, data: URL, digest: String), any Error>?
        func get() async throws -> (video: URL, data: URL, digest: String) {
            if let made { return try await made.value }
            let task = Task { () async throws -> (video: URL, data: URL, digest: String) in
                let folder = ScenesFixture.temporary("composite")
                let photo = ScenesFixture.shared.appendingPathComponent("fixtures/person-mask/long-hair.jpg")
                let cutout = try await TestScene.cutout(photo: photo)
                let video = folder.appendingPathComponent("person.mov")
                try await TestVideo.write(TestScene.single(cutout, size: CGSize(width: 540, height: 960)), options: TestVideo.Options(duration: 3), to: video)
                let data = folder.appendingPathComponent("data", isDirectory: true)
                let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
                let digest = try assets.store(ScenesFixture.page("good"))
                try assets.allow(digest)
                return (video: video, data: data, digest: digest)
            }
            made = task
            return try await task.value
        }
    }

    /// A render of the 3 s recording with the `good` page: "11 MONTHS" behind the person's head from 0.5 s to 2.5 s
    /// (frames 15 to 74; 160 px at y 80 of 1920, rows 40 to 120 here), its title in front at the bottom (96 px at y 1700,
    /// rows 850 to 898).
    static func request(layers: [ProjectScene.Layer] = [.behind, .front], controls: ProjectClipControls? = nil, data extra: [String: Any] = [:],
                        dataFolder: URL? = nil) async throws -> RenderRequest {
        let shared = try await Shared.one.get()
        let root = dataFolder ?? shared.data
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 144_000, kept: [MediaInterval(startSample: 0, endSample: 144_000)])
        var request = RenderRequest(sourceURL: shared.video, plan: plan, output: OutputSpec(size: size, fps: 30, videoBitrate: 4_000_000))
        request.sourceContentKey = contentKey
        request.clipControls = controls
        var page = try JSONSerialization.jsonObject(with: ScenesFixture.data("good")) as! [String: Any]
        // One group, frames 15…74: its beat runs from the group's frame 0 for 60 frames.
        page["beats"] = (page["beats"] as! [[String: Any]]).filter { $0["id"] as? String == "months" }
            .map { var b = $0; b["y"] = 80; b["start"] = 0; b["end"] = 2; return b }
        var title = page["title"] as! [String: Any]
        title["y"] = 1700
        page["title"] = title
        for (k, v) in extra { page[k] = v }
        request.scene = SceneRenderInput(sceneId: "scene-1", asset: shared.digest,
                                         folder: SceneRenderInput.folder(asset: shared.digest, dataRoot: root),
                                         cache: root.appendingPathComponent("Cache", isDirectory: true), layers: layers, shape: .portrait,
                                         beats: [SceneBeatTime(id: "months", start: 0.5, end: 2.5)],
                                         groups: [SceneGroup(frames: 15..<75, beats: [SceneBeatTime(id: "months", start: 0, end: 2)],
                                                             data: ScenesFixture.json(page))],
                                         fps: 30, frameCount: 90, width: 1080, height: 1920, captions: .shown)
        return request
    }

    /// The compositor's frames at `indices`, read as the exporter reads them, before the encoder (tightly packed BGRA).
    static func frames(_ graph: RenderGraph, _ indices: [Int]) async throws -> [Int: [UInt8]] {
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
            var frames: [Int: [UInt8]] = [:]
            while frames.count < indices.count, let sample = MediaReadQueue.copyNext(output) {
                let index = Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds * 30).rounded())
                if indices.contains(index), let buffer = CMSampleBufferGetImageBuffer(sample) { frames[index] = packed(buffer) }
            }
            return frames
        }
    }

    static func bytes(_ image: CGImage) throws -> [UInt8] {
        let data = try #require(image.dataProvider?.data as Data?)
        #expect(image.bytesPerRow == 4 * image.width && image.bitmapInfo.contains(.byteOrder32Little))
        return [UInt8](data)
    }

    /// The person mask of the picture at `seconds`, at the render's size (the recording is the render's size and shape).
    static func mask(at seconds: Double, data: URL, key: String = contentKey) async throws -> [UInt8] {
        let shared = try await Shared.one.get()
        let folder = try #require(PersonMasks.cacheFolder(contentKey: key, cache: data.appendingPathComponent("Cache"), create: true))
        let masks = try await PersonMasks.open(recording: shared.video, contentKey: key, folder: folder)
        let frame = try #require(masks.mask(at: CMTime(seconds: seconds, preferredTimescale: 600)).frame)
        let buffer = frame.buffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), bpr = CVPixelBufferGetBytesPerRow(buffer)
        #expect(w == size.width && h == size.height)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        return (0..<h).flatMap { y in (0..<w).map { base[y * bpr + $0] } }
    }

    /// Where `with` differs from `without` by more than 1 in any channel, inside the person (every neighbour masked) and
    /// outside it (no neighbour masked), counted over rows `rows`.
    static func differences(_ with: [UInt8], _ without: [UInt8], mask: [UInt8], rows: Range<Int>, flipped: Bool = false) -> (person: Int, personPixels: Int, outside: Int) {
        let w = size.width
        var person = 0, personPixels = 0, outside = 0
        for y in rows {
            for x in 1..<(w - 1) {
                let mx = flipped ? w - 1 - x : x
                let around = (-1...1).flatMap { dy in (-1...1).map { dx in mask[(y + dy) * w + mx + dx] } }
                let i = (y * w + x) * 4
                let differs = (0..<3).contains { abs(Int(with[i + $0]) - Int(without[i + $0])) > 1 }
                if around.allSatisfy({ $0 == 255 }) { personPixels += 1; if differs { person += 1 } }
                else if around.allSatisfy({ $0 == 0 }), differs { outside += 1 }
            }
        }
        return (person, personPixels, outside)
    }

    @Test(arguments: [false, true]) func previewStillsAndTheExportShowTheSameFrame(flipped: Bool) async throws {
        var controls: ProjectClipControls?
        if flipped { var c = ProjectClipControls(clipId: "clip-main"); c.flipHorizontal = true; controls = c }
        var request = try await Self.request(controls: controls)
        let export = try await CompositionBuilder().build(request)
        let scene = try #require(export.scene)
        let seen = Mutex<[Double]>([])
        try await scene.prepare { p in seen.withLock { $0.append(p) } }
        #expect(seen.withLock { $0.last } == 1)
        #expect(seen.withLock { zip($0, $0.dropFirst()).allSatisfy { $0 <= $1 } }, "progress only goes up")
        let exported = try await Self.frames(export, [5, 20, 45, 74, 80])
        #expect(exported.count == 5)
        // Preview's stills are byte for byte the export's frames.
        request.forPreview = true
        let preview = try await CompositionBuilder().build(request)
        for n in [20, 45, 74] {
            let still = try await ClipStillFrame.capture(preview, renderedSeconds: Double(n) / 30)
            #expect(try Self.bytes(await still.still(colorOf: controls)) == exported[n], "frame \(n)")
        }
        // Outside the beat the frame is exactly the frame without a scene; inside it, the words are behind the person.
        var plain = try await Self.request(controls: controls)
        plain.scene = nil
        let without = try await Self.frames(CompositionBuilder().build(plain), [5, 45, 80])
        #expect(exported[5] == without[5] && exported[80] == without[80])
        let mask = try await Self.mask(at: 1.5, data: Shared.one.get().data)
        let d = Self.differences(try #require(exported[45]), try #require(without[45]), mask: mask, rows: 40..<120, flipped: flipped)
        #expect(d.personPixels > 2_000, "the person crosses the words: \(d)")
        #expect(Double(d.person) <= Double(d.personPixels) * 0.002, "the person is in front of the words: \(d)")
        #expect(d.outside > 1_000, "the words show beside the person: \(d)")
        // The title is `front`: over the person too.
        let f = Self.differences(try #require(exported[45]), try #require(without[45]), mask: mask, rows: 850..<900, flipped: flipped)
        #expect(f.person > 1_000, "the title covers the person: \(f)")
        print("frame 45\(flipped ? ", flipped" : ""): words rows \(d), title rows \(f)")
        // A mask that is not made when the export's compositor reaches it (another recording key here, and nothing made its
        // masks) fails the frame instead of waiting there for a repair (second review, F): an export makes every mask it
        // shows before it draws, the cover's too.
        var unmasked = try await Self.request(controls: controls)
        unmasked.sourceContentKey = String(repeating: flipped ? "7" : "6", count: 64)
        let again = try await Self.frames(CompositionBuilder().build(unmasked), [45])
        #expect(again[45] == nil, "no frame without its mask")
    }

    /// An export draws what is missing first, with its progress, and fails in plain words when it can't.
    @Test func anExportIsCompleteOrItFails() async throws {
        // Without this Mac's OK nothing is drawn.
        let other = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: other.appendingPathComponent("Scenes", isDirectory: true))
        let digest = try assets.store(ScenesFixture.page("good"))
        let unallowed = try #require(try await CompositionBuilder().build(Self.request(dataFolder: other)).scene)
        await #expect(throws: VoxClipError.exportFailed("This clip's graphics need your OK before VoxClip draws them.")) { try await unallowed.prepare() }
        // A folder changed since it was made, or gone.
        try assets.allow(digest)
        try Data("changed".utf8).write(to: assets.folder(digest).appendingPathComponent("note.txt"))
        await #expect(throws: VoxClipError.exportFailed("The scene's files changed since it was made.")) { try await unallowed.prepare() }
        try FileManager.default.removeItem(at: assets.folder(digest))
        await #expect(throws: VoxClipError.exportFailed("The scene's files are not on this Mac.")) { try await unallowed.prepare() }
        let drawn = (try? FileManager.default.contentsOfDirectory(atPath: other.appendingPathComponent("Cache/scenes").path)) ?? []
        #expect(drawn.isEmpty, "nothing drawn: \(drawn)")
        // An export graph that was not prepared fails on its first frame inside a beat instead of leaving the scene out.
        let fresh = try await Self.request(data: ["run": "unprepared"])
        let frames = try await Self.frames(CompositionBuilder().build(fresh), [5, 20])
        #expect(frames[20] == nil, "frame 20 needs graphics that are not drawn")
        // The real export draws first and finishes.
        let job = try await Self.request(data: ["run": "export"])
        let out = ScenesFixture.temporary("out").appendingPathComponent("clip.mp4")
        let phases = Mutex<[ExportProgress]>([])
        _ = try await AVExporter(appVersion: "0.1.0").export(ExportJob(render: job, outputURL: out)) { p in phases.withLock { $0.append(p) } }
        #expect(FileManager.default.fileExists(atPath: out.path))
        let preparing = phases.withLock { $0.filter { $0.phase == .preparing }.compactMap(\.fraction) }
        #expect(preparing.contains { $0 > 0 && $0 < 1 } && preparing.last == 1, "\(preparing)")
        let graph = try await CompositionBuilder().build(job)
        #expect(try #require(graph.scene).store.hasChunk(graph.scene!.keys[0].value, .behind, chunk: 1))
    }

    /// Look change 2: a still that waits for the scene (the chat's finished frames, a marked frame) draws only its own
    /// frame, keeps it for that still and writes no chunk; it is the export's frame byte for byte. A still that only
    /// helps the hand (hover, Compare) never waits: it shows what the cache has.
    @Test func aStillDrawsOneFrameNotThirty() async throws {
        let other = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: other.appendingPathComponent("Scenes", isDirectory: true))
        try assets.allow(try assets.store(ScenesFixture.page("good")))
        var request = try await Self.request(dataFolder: other)
        var plain = request
        plain.scene = nil
        request.forPreview = true
        plain.forPreview = true
        let preview = try await CompositionBuilder().build(request)
        let scene = try #require(preview.scene)
        let still = try await ClipStillFrame.capture(preview, renderedSeconds: 45.0 / 30)
        let withoutScene = try Self.bytes(await ClipStillFrame.capture(CompositionBuilder().build(plain), renderedSeconds: 45.0 / 30).still(colorOf: nil))
        // For the hand: nothing drawn yet, so the frame as it is without the scene (its captions are shown anyway).
        #expect(try Self.bytes(await still.still(colorOf: nil)) == withoutScene)
        let started = Date()
        let finished = try Self.bytes(await still.still(colorOf: nil, waitsForScene: true))
        let took = Date().timeIntervalSince(started)
        #expect(finished != withoutScene, "the still shows the scene")
        let drawn = (try? FileManager.default.contentsOfDirectory(atPath: scene.store.folder(scene.keys[0].value).path)) ?? []
        #expect(drawn.filter { $0.hasSuffix(".vxsf") }.isEmpty, "no chunk is written for a still: \(drawn)")
        // The export's frame 45, from chunks drawn whole.
        request.forPreview = false
        let export = try await CompositionBuilder().build(request)
        try await #require(export.scene).prepare()
        #expect(try await Self.frames(export, [45])[45] == finished, "the same bytes")
        print(String(format: "a still that waits: %.1f s for one frame (load %@)", took, SceneDrawTests.load()))
    }

    /// Look change 4 in pictures: a scene this Mac no longer allows leaves the preview's frames and stills exactly as
    /// without it, even with its frames in the cache.
    @Test func aSceneThatCantBeShownLeavesTheFrameAsItWas() async throws {
        let other = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: other.appendingPathComponent("Scenes", isDirectory: true))
        try assets.allow(try assets.store(ScenesFixture.page("good")))
        var request = try await Self.request(layers: [.front], dataFolder: other)
        try await #require(try await CompositionBuilder().build(request).scene).prepare()
        // The permission goes (the list is this Mac's, never the project's).
        try Data(#"{"schema":"voxclip-scene-allow/1","digests":[]}"#.utf8).write(to: assets.allowList)
        request.forPreview = true
        var plain = request
        plain.scene = nil
        let preview = try await CompositionBuilder().build(request)
        #expect(preview.scene?.problem == "This clip's graphics need your OK before VoxClip draws them.")
        let frames = try await Self.frames(preview, [45]), without = try await Self.frames(CompositionBuilder().build(plain), [45])
        #expect(frames[45] != nil && frames[45] == without[45])
        let still = try await ClipStillFrame.capture(preview, renderedSeconds: 45.0 / 30)
        #expect(try Self.bytes(await still.still(colorOf: nil, waitsForScene: true)) == without[45])
    }

    /// No scene: no helper, no drawn frames, no masks. A scene with only `front` needs no masks.
    @Test func aClipWithoutASceneCostsNothing() async throws {
        let data = ScenesFixture.temporary("data")
        var plain = try await Self.request(dataFolder: data)
        plain.scene = nil
        let graph = try await CompositionBuilder().build(plain)
        #expect(graph.scene == nil)
        let instructions = graph.videoComposition.instructions.compactMap { $0 as? RenderInstruction }
        #expect(!instructions.isEmpty && instructions.allSatisfy { $0.scene == nil })
        #expect(!FileManager.default.fileExists(atPath: data.appendingPathComponent("Cache").path))
        // The page is on this Mac and allowed, so the scene can be shown (look change 4); still no masks for `front`.
        let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
        try assets.allow(try assets.store(ScenesFixture.page("good")))
        let front = try await CompositionBuilder().build(Self.request(layers: [.front], dataFolder: data))
        #expect(front.scene != nil && front.scene?.needsMasks == false && front.scene?.problem == nil)
        #expect(!FileManager.default.fileExists(atPath: data.appendingPathComponent("Cache/\(Self.contentKey)").path), "no masks for front")
        // A render in another shape has no scene frame to show.
        #expect(front.scene?.frame(at: CMTime(value: 30, timescale: 30), size: CGSize(width: 960, height: 540)) == nil)
        #expect(front.scene?.frame(at: CMTime(value: 30, timescale: 30), size: CGSize(width: 540, height: 960)) == 30)
        #expect(front.scene?.frame(at: CMTime(value: 10, timescale: 30), size: CGSize(width: 540, height: 960)) == nil, "before the beat")
    }
}

/// What a render gets from a clip's scene (the v11 golden project: beats w2…w4 and w9…w12, variants 9:16 and 16:9).
@Suite struct SceneRenderInputTests {
    static func project() throws -> Project {
        try ProjectJSON.decode(Data(contentsOf: ScenesFixture.shared.appendingPathComponent("fixtures/scenes/v11-project.voxclip")))
    }

    static func resolve(_ project: Project, clip: String? = "clip-main", size: PixelSize = PixelSize(width: 1080, height: 1920)) throws -> SceneRenderInput? {
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clip)
        return SceneRenderInput.resolve(project: project, clipID: clip, timeline: timeline, speed: ClipSpeedTiming(speed: 1),
                                        output: OutputSpec(size: size, fps: 30, videoBitrate: 1), dataRoot: URL(fileURLWithPath: "/data"))
    }

    @Test func aRenderGetsItsShapesDataAndFrames() throws {
        let project = try Self.project()
        let input = try #require(try Self.resolve(project))
        #expect(input.shape == .portrait && input.width == 1080 && input.height == 1920)
        #expect(input.folder.path == "/data/Scenes/\(project.scenes[0].asset)" && input.cache.path == "/data/Cache")
        #expect(input.frames == [9..<69, 120..<195])
        let clipTimeline = try RenderCallerInputs.timeline(project: project, clipID: "clip-main")
        #expect(input.frameCount == RenderFrames.count(renderedSamples: ClipSpeedTiming(speed: 1).renderedSamples(of: clipTimeline),
                                                       sampleRate: clipTimeline.sampleRate, fps: 30), "\(input.frameCount)")
        #expect(input.frameCount >= 195)
        #expect(input.layers == [.behind, .front] && input.captions == project.scenes[0].captions)
        // One group per beat here, each counted from its own frame 0.
        let beats = try input.groups.map { group in (try JSONSerialization.jsonObject(with: group.data) as! [String: Any])["beats"] as! [[String: Any]] }
        #expect(beats.map { $0.map { $0["id"] as! String } } == [["intro"], ["chart"]])
        #expect(beats.map { $0[0]["start"] as! Double } == [0, 0] && beats.map { $0[0]["end"] as! Double } == [2, 2.5])
        // Half the size, same shape: the same drawing.
        #expect(try Self.resolve(project, size: PixelSize(width: 540, height: 960)) == input)
        #expect(try Self.resolve(project, size: PixelSize(width: 1920, height: 1080))?.shape == .landscape)
        #expect(try Self.resolve(project, size: PixelSize(width: 1080, height: 1080)) == nil, "no 1:1 variant")
        #expect(try Self.resolve(project, size: PixelSize(width: 1440, height: 1080)) == nil, "4:3 is no shape")
        #expect(try Self.resolve(project, clip: nil) == nil, "the full take has no scene")
        var off = project
        off.scenes[0].enabled = false
        #expect(try Self.resolve(off) == nil)
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: "clip-main")
        let sources = input.sourceRanges(timeline: timeline, speed: ClipSpeedTiming(speed: 1)).flatMap { [$0.lowerBound, $0.upperBound] }
        #expect(sources.map { ($0 * 30).rounded() } == [9, 69, 120, 195], "\(sources)")
        #expect(input.shows(9) && !input.shows(8) && input.shows(68) && !input.shows(69) && input.shows(194) && !input.shows(195))
    }

    /// A render whose shape has no variant has no scene, and its request says which shapes the scene was made for, so the
    /// app can say "made for 9:16".
    @Test func aShapeWithoutAVariantSaysWhatItIsMadeFor() throws {
        let project = try Self.project()
        func prepared(_ size: PixelSize, clip: String? = "clip-main", _ project: Project = project) throws -> RenderRequest {
            let request = RenderRequest(sourceURL: URL(fileURLWithPath: project.media.source.absolutePath),
                                        plan: try RenderCallerInputs.editPlan(project: project, clipID: clip),
                                        output: OutputSpec(size: size, fps: 30, videoBitrate: 1))
            return try RenderCallerInputs.prepare(request, project: project, clipID: clip, dataRoot: URL(fileURLWithPath: "/data"))
        }
        let square = try prepared(PixelSize(width: 1080, height: 1080))
        #expect(square.scene == nil && square.sceneMadeFor == [.landscape, .portrait])
        #expect(try prepared(PixelSize(width: 1440, height: 1080)).sceneMadeFor == [.landscape, .portrait], "4:3 is no shape")
        let portrait = try prepared(PixelSize(width: 1080, height: 1920))
        #expect(portrait.scene != nil && portrait.sceneMadeFor.isEmpty)
        #expect(try prepared(PixelSize(width: 1080, height: 1080), clip: nil).sceneMadeFor.isEmpty, "the full take has no scene")
        var off = project
        off.scenes[0].enabled = false
        #expect(try prepared(PixelSize(width: 1080, height: 1080), off).sceneMadeFor.isEmpty, "switched off")
    }

    /// Change one word of the page's text, one colour, one cut: only then does a group's key change (its data or its
    /// frame count), and only the group it touches; captions, a corrected spoken word or a cut before the beats change
    /// nothing; going back gives the first keys again, so Undo finds them in the cache.
    @Test func onlyAWordAColourOrACutChangesTheKey() throws {
        let golden = try Self.project()
        func keys(_ project: Project) throws -> [[String]] {
            let input = try #require(try Self.resolve(project))
            return input.groups.map { [String(decoding: $0.data, as: UTF8.self), "\($0.frames.count)"] }
        }
        let first = try keys(golden)
        #expect(first.count == 2)
        func edited(_ change: (inout [String: JSONValue]) -> Void) throws -> Project {
            guard case .object(var data) = try #require(golden.scenes[0].variant(for: .portrait)) else { throw CocoaError(.coderReadCorrupt) }
            change(&data)
            return try ProjectScenes.apply(.setVariant(clipId: "clip-main", shape: .portrait, data: .object(data)), to: golden).project
        }
        let word = try keys(edited { data in
            guard case .array(var beats) = data["beats"], case .object(var intro) = beats[0] else { return }
            intro["text"] = .string("WE DID IT"); beats[0] = .object(intro); data["beats"] = .array(beats)
        })
        #expect(word[0] != first[0] && word[1] == first[1], "a word: only its group")
        let colour = try keys(edited { data in data["colors"] = .object(["text": .string("#ffffff"), "accent": .string("#ff5050")]) })
        #expect(colour[0] != first[0] && colour[1] != first[1], "a colour both groups use: both")
        var inside = golden
        inside.edits.cutWordIds = ["w10"]
        let cut = try keys(inside)
        #expect(cut[0] == first[0] && cut[1] != first[1] && cut[1][1] != first[1][1], "a cut inside the chart: only the chart, shorter")
        // (Cutting w1 would pull the opening beat's lead-in, 0.2 s before w2, past the clip's start: it is held inside the
        // clip, so that beat really changes.)
        var between = golden
        between.edits.cutWordIds = ["w6"]
        #expect(try keys(between) == first, "a cut between the beats moves the chart and draws nothing again")
        var unrelated = golden
        unrelated.edits.corrections["w3"] = "that"
        unrelated.captions.position = CaptionPosition(x: 0.5, y: 0.3)
        #expect(try keys(unrelated) == first, "a corrected spoken word and the captions' place change no graphics")
        #expect(try keys(Self.project()) == first, "back where it was: the first keys, found in the cache")
    }

    @Test func shapesByRatio() {
        #expect(SceneRenderInput.shape(of: PixelSize(width: 1080, height: 1350)) == .portraitFourFive)
        #expect(SceneRenderInput.shape(of: PixelSize(width: 720, height: 1280)) == .portrait)
        #expect(SceneRenderInput.shape(of: PixelSize(width: 1280, height: 720)) == .landscape)
        #expect(SceneRenderInput.shape(of: PixelSize(width: 0, height: 720)) == nil)
    }
}
