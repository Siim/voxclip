@preconcurrency import AVFoundation
import CoreImage
import Foundation
import PersonMaskTestSupport
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// The scene's compositor under the camera's moves and covers (doc/spec/scenes.md section 18): the person stays in front
/// of `under` wherever a turned recording, the clip's turn, a face zoom or a motion crop puts them; B-roll and a stacked
/// video fade `under` out with them while `front` stays; hidden captions are hidden only inside the beat.
///
/// The `backdrop` page fills `under` with flat magenta and puts a green bar in `front` (rows 850 to 910 here), so what is
/// magenta in a frame is not the person. A truth video of the same motion (white where the person is) rendered with the
/// same moves says where the person must be, without working out any move by hand.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
struct SceneMovesTests {
    static let size = SceneCompositeTests.size
    static let upright = String(repeating: "a", count: 64)
    static let turned = String(repeating: "b", count: 64)

    /// The recordings (upright and stored turned) with their truths, and the data folder with the page, made once.
    actor Shared {
        static let one = Shared()
        struct Made: Sendable {
            let upright: URL, uprightTruth: URL, turned: URL, turnedTruth: URL, data: URL, digest: String
        }
        private var made: Task<Made, any Error>?
        func get() async throws -> Made {
            if let made { return try await made.value }
            let task = Task { () async throws -> Made in
                let folder = ScenesFixture.temporary("moves")
                let photo = ScenesFixture.shared.appendingPathComponent("fixtures/person-mask/long-hair.jpg")
                let scene = TestScene.single(try await TestScene.cutout(photo: photo), size: CGSize(width: 540, height: 960))
                var urls: [URL] = []
                for (name, picture, rotated) in [("upright", scene, false), ("upright-truth", scene.asTruth, false),
                                                 ("turned", scene, true), ("turned-truth", scene.asTruth, true)] {
                    var options = TestVideo.Options(duration: 3)
                    options.rotated = rotated
                    let url = folder.appendingPathComponent("\(name).mov")
                    try await TestVideo.write(picture, options: options, to: url)
                    urls.append(url)
                }
                let data = folder.appendingPathComponent("data", isDirectory: true)
                let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
                let digest = try assets.store(ScenesFixture.page("backdrop"))
                try assets.allow(digest)
                return Made(upright: urls[0], uprightTruth: urls[1], turned: urls[2], turnedTruth: urls[3], data: data, digest: digest)
            }
            made = task
            return try await task.value
        }
    }

    /// A 3 s render of `video` with the backdrop over frames 15 to 74 (0.5 s to 2.5 s); no scene when `scene` is false.
    static func request(_ video: URL, key: String, layers: [ProjectScene.Layer] = [.under, .front], scene: Bool = true,
                        controls: ProjectClipControls? = nil, captions: ProjectScene.Captions = .shown) async throws -> RenderRequest {
        let shared = try await Shared.one.get()
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 144_000, kept: [MediaInterval(startSample: 0, endSample: 144_000)])
        var request = RenderRequest(sourceURL: video, plan: plan, output: OutputSpec(size: size, fps: 30, videoBitrate: 4_000_000))
        request.sourceContentKey = key
        request.clipControls = controls
        guard scene else { return request }
        var page = try JSONSerialization.jsonObject(with: ScenesFixture.data("backdrop")) as! [String: Any]
        page["beats"] = [["id": "backdrop", "name": "Backdrop", "start": 0, "end": 2]]
        request.scene = SceneRenderInput(sceneId: "scene-1", asset: shared.digest,
                                         folder: SceneRenderInput.folder(asset: shared.digest, dataRoot: shared.data),
                                         cache: shared.data.appendingPathComponent("Cache", isDirectory: true), layers: layers, shape: .portrait,
                                         beats: [SceneBeatTime(id: "backdrop", start: 0.5, end: 2.5)],
                                         groups: [SceneGroup(frames: 15..<75, beats: [SceneBeatTime(id: "backdrop", start: 0, end: 2)],
                                                             data: ScenesFixture.json(page))],
                                         fps: 30, frameCount: 90, width: 1080, height: 1920, captions: captions)
        return request
    }

    /// The export's frames at `indices` (drawn and masked first), through `zoom` when given: every instruction with that
    /// face zoom, as a Voice Lab cut's punch-in sets it.
    static func frames(_ request: RenderRequest, _ indices: [Int], zoom: (scale: Double, x: Double, y: Double)? = nil) async throws -> [Int: [UInt8]] {
        var graph = try await CompositionBuilder().build(request)
        if let scene = graph.scene { try await scene.prepare() }
        if let zoom, let composition = graph.videoComposition.mutableCopy() as? AVMutableVideoComposition {
            composition.instructions = composition.instructions.compactMap { $0 as? RenderInstruction }.map { i in
                RenderInstruction(timeRange: i.timeRange, sourceTrackID: i.sourceTrackID, request: i.request, orientation: i.orientation,
                    rasterizer: i.rasterizer, sourceLogProfile: i.sourceLogProfile, sourceLogChoice: i.sourceLogChoice,
                    recordingLogProfiles: i.recordingLogProfiles, legacyRasterizer: i.legacyRasterizer, disclosure: i.disclosure,
                    demoLayer: i.demoLayer, contextDemoLease: i.contextDemoLease, videoZoom: zoom.scale, videoAnchorX: zoom.x,
                    videoAnchorY: zoom.y, partReframe: i.partReframe, lipsyncLayers: i.lipsyncLayers, colorCorrection: i.colorCorrection,
                    effects: i.effects, footage: i.footage, storyLayer: i.storyLayer, scene: i.scene)
            }
            graph = RenderGraph(composition: graph.composition, videoTrack: graph.videoTrack, audioTrack: graph.audioTrack,
                                videoComposition: composition, audioMix: graph.audioMix, renderSize: graph.renderSize,
                                frameDuration: graph.frameDuration)
        }
        return try await SceneCompositeTests.frames(graph, indices)
    }

    /// Flat magenta from `under` (allowing for the person's soft edge, which is either).
    static func isBackdrop(_ p: [UInt8], _ i: Int) -> Bool { p[i + 2] > 200 && p[i + 1] < 60 && p[i] > 200 }

    /// How well the person in a frame with the backdrop (what isn't magenta) matches the truth frame (white), above the
    /// bar: the share of their union they share.
    static func overlap(_ frame: [UInt8], _ truth: [UInt8]) -> (iou: Double, person: Int, truth: Int) {
        var both = 0, either = 0, person = 0, white = 0
        for y in 0..<840 {
            for x in 0..<size.width {
                let i = (y * size.width + x) * 4
                let a = !isBackdrop(frame, i), b = truth[i + 1] > 128
                if a { person += 1 }
                if b { white += 1 }
                if a && b { both += 1 }
                if a || b { either += 1 }
            }
        }
        return (either > 0 ? Double(both) / Double(either) : 0, person, white)
    }

    /// The share of pixels above the bar that are the backdrop.
    static func backdropShare(_ frame: [UInt8]) -> Double {
        var n = 0
        for y in 0..<840 { for x in 0..<size.width where isBackdrop(frame, (y * size.width + x) * 4) { n += 1 } }
        return Double(n) / Double(840 * size.width)
    }

    /// The share of the bar's rows that are its green.
    static func barShare(_ frame: [UInt8]) -> Double {
        var n = 0
        for y in 852..<908 { for x in 0..<size.width { let i = (y * size.width + x) * 4; if frame[i + 1] > 200 && frame[i] < 60 && frame[i + 2] < 60 { n += 1 } } }
        return Double(n) / Double(56 * size.width)
    }

    @Test func thePersonStaysInFrontWhereverTheCameraMoves() async throws {
        let shared = try await Shared.one.get()
        var turn = ProjectClipControls(clipId: "clip")
        turn.rotationDegrees = 90
        var flip = ProjectClipControls(clipId: "clip")
        flip.flipHorizontal = true
        let motion = [MotionCue(id: "push", clipID: "clip", sourceStart: 0, sourceEnd: 3,
                                keyframes: [MotionKeyframe(progress: 0, scale: 1.6, anchorX: 0.35, anchorY: 0.3),
                                            MotionKeyframe(progress: 1, scale: 1.6, anchorX: 0.35, anchorY: 0.3)])]
        struct Case { let name: String; let video: URL; let truth: URL; let key: String; var controls: ProjectClipControls? = nil
                      var motion: [MotionCue] = []; var zoom: (scale: Double, x: Double, y: Double)? = nil }
        let cases = [
            Case(name: "upright", video: shared.upright, truth: shared.uprightTruth, key: Self.upright),
            Case(name: "a turned recording", video: shared.turned, truth: shared.turnedTruth, key: Self.turned),
            Case(name: "the clip turned", video: shared.upright, truth: shared.uprightTruth, key: Self.upright, controls: turn),
            Case(name: "the clip flipped", video: shared.upright, truth: shared.uprightTruth, key: Self.upright, controls: flip),
            Case(name: "a motion crop", video: shared.upright, truth: shared.uprightTruth, key: Self.upright, motion: motion),
            Case(name: "a face zoom", video: shared.upright, truth: shared.uprightTruth, key: Self.upright, zoom: (1.5, 0.5, 0.3)),
        ]
        var lines: [String] = []
        var baseline: [UInt8]?
        for c in cases {
            var request = try await Self.request(c.video, key: c.key, controls: c.controls)
            var truth = try await Self.request(c.truth, key: String(repeating: "0", count: 64), scene: false, controls: c.controls)
            request.motionCues = c.motion; request.motionClipID = "clip"
            truth.motionCues = c.motion; truth.motionClipID = "clip"
            let frame = try #require(try await Self.frames(request, [45], zoom: c.zoom)[45], "\(c.name)")
            let white = try #require(try await Self.frames(truth, [45], zoom: c.zoom)[45], "\(c.name)")
            let o = Self.overlap(frame, white)
            #expect(o.iou > 0.9, "\(c.name): \(o)")
            #expect(Self.barShare(frame) > 0.99, "\(c.name): front stays over everything")
            if c.name == "upright" { baseline = white }
            // The same frame against the upright truth: how far off a mask that missed the move would be.
            let unmoved = baseline.map { Self.overlap(frame, $0).iou } ?? 1
            lines.append(String(format: "%@ %.3f (unmoved truth %.3f)", c.name, o.iou, unmoved))
        }
        print("the person in front of under, overlap with the truth: " + lines.joined(separator: "; "))
    }

    /// A B-roll cutaway and a stacked video cover the camera: `under` fades out with their fade and `front` stays.
    @Test func coversFadeUnderAndKeepFront() async throws {
        let shared = try await Shared.one.get()
        for kind in [ClipFootage.Kind.bRoll, .videoStack] {
            var request = try await Self.request(shared.upright, key: Self.upright)
            var cover = ClipFootage(id: "cover", clipID: "clip", kind: kind, start: 1.0, end: 2.0,
                                    footage: .init(sourceKey: String(repeating: "c", count: 64), start: 0))
            cover.fadeInSeconds = 0.5
            request.footage = [.init(entry: cover, url: shared.uprightTruth)]
            let frames = try await Self.frames(request, [25, 33, 45])
            let before = try #require(frames[25]), fading = try #require(frames[33]), covered = try #require(frames[45])
            let shares = [before, fading, covered].map(Self.backdropShare)
            // The person fills most of the frame: about 13 % of it is the backdrop beside them.
            #expect(shares[0] > 0.05, "\(kind) before the cover: \(shares)")
            #expect(shares[2] < 0.001, "\(kind) covered: no under: \(shares)")
            #expect([before, fading, covered].allSatisfy { Self.barShare($0) > 0.99 }, "\(kind): front stays")
            // Fading in (opacity 0.2 at frame 33): under shows at 0.8, no longer flat magenta but still mostly magenta's hue.
            var reds = 0.0, n = 0.0
            for y in 0..<840 { for x in 0..<Self.size.width { let i = (y * Self.size.width + x) * 4; if Self.isBackdrop(before, i) { reds += Double(fading[i + 2]); n += 1 } } }
            let red = reds / max(1, n)
            #expect(red > 150 && red < 250, "\(kind) fading: under at most of its strength: \(red)")
            print(String(format: "%@: backdrop share before %.3f, fading %.3f, covered %.4f; red where it was %.0f", "\(kind)", shares[0], shares[1], shares[2], red))
        }
    }

    /// `captions: hidden` takes VoxClip's captions out of the frames inside the beat only.
    @Test func hiddenCaptionsAreHiddenOnlyInsideTheBeat() async throws {
        let shared = try await Shared.one.get()
        let resources = SharedResources(root: ScenesFixture.shared)
        let pipeline = try CaptionPipeline(shared: resources)
        let style = try JSONDecoder().decode(CaptionStyle.self, from: Data(contentsOf: ScenesFixture.shared.appendingPathComponent("caption-styles/styles/vox-bold.json")))
        let words = [CaptionWord(id: "w1", text: "Eleven", start: 0, end: 1), CaptionWord(id: "w2", text: "months", start: 1, end: 2),
                     CaptionWord(id: "w3", text: "later", start: 2, end: 3)]
        func captioned(_ request: RenderRequest) async throws -> RenderRequest {
            var result = request
            let layout = try await pipeline.layout(words: words, language: "en", style: style, position: .init(x: 0.5, y: 0.7),
                                                   frame: request.output.size, duration: request.timeline.duration)
            result.captionLayout = layout
            result.captions = layout.track
            return result
        }
        let hidden = try await Self.frames(captioned(Self.request(shared.upright, key: Self.upright, layers: [.front], captions: .hidden)), [5, 45, 80])
        let shown = try await Self.frames(captioned(Self.request(shared.upright, key: Self.upright, scene: false)), [5, 45, 80])
        let none = try await Self.frames(Self.request(shared.upright, key: Self.upright, scene: false), [45])
        /// The same above the bar, to 1 in each channel.
        func same(_ a: [UInt8]?, _ b: [UInt8]?) throws -> Bool {
            let a = try #require(a), b = try #require(b)
            return !(0..<(840 * Self.size.width * 4)).contains { $0 % 4 != 3 && abs(Int(a[$0]) - Int(b[$0])) > 1 }
        }
        #expect(try !same(shown[45], none[45]), "the captions show in this frame without a scene")
        #expect(try same(hidden[45], none[45]), "inside the beat: no captions")
        #expect(try same(hidden[5], shown[5]) && same(hidden[80], shown[80]), "outside it: the captions as always")
    }

    /// The mask is the mask of the picture shown (review 4b, 7), in preparing and in drawing: during a freeze the held
    /// picture's, and after it the moving one's again.
    @Test func aFreezeHoldsItsPicturesMask() async throws {
        let shared = try await Shared.one.get()
        // A recording key of its own: no other test has made these masks.
        var request = try await Self.request(shared.upright, key: String(repeating: "e", count: 64))
        request.effects = ClipEffectsRenderInput(effects: [ClipEffect(id: "freeze", clipId: "clip", kind: .freeze, start: 0.2, end: 1.5)],
                                                 soundURLs: [:])
        let export = try #require(try await CompositionBuilder().build(request).scene)
        try await export.prepare()
        // A preview makes no mask while it looks one up: what it finds is what the export prepared.
        var previewRequest = request
        previewRequest.forPreview = true
        let preview = try #require(try await CompositionBuilder().build(previewRequest).scene)
        guard case .mask(let held) = try preview.person(atEdited: 1.0) else { Issue.record("no mask of the held picture"); return }
        #expect(abs(held.frameTime.start.seconds - 0.2) < 0.001, "the held picture's: \(held.frameTime.start.seconds)")
        guard case .mask(let moving) = try preview.person(atEdited: 1.6) else { Issue.record("no mask after the freeze"); return }
        #expect(abs(moving.frameTime.start.seconds - 1.6) < 1.0 / 30, "\(moving.frameTime.start.seconds)")
    }

    /// The mask follows the freezes the video really applies (second review, C): of two freezes, 0.6–1.6 s and 1.1–2.1 s,
    /// the later holds its picture over the earlier from 1.1 s on; a freeze shorter than a frame (2.29–2.31 s) holds
    /// nothing. The export prepares those masks and the preview finds them.
    @Test func theMaskFollowsTheFreezesTheVideoApplies() async throws {
        let shared = try await Shared.one.get()
        var request = try await Self.request(shared.upright, key: String(repeating: "d", count: 64))
        let freezes = [(0.6, 1.6), (1.1, 2.1), (2.29, 2.31)].enumerated().map { index, range in
            ClipEffect(id: "freeze-\(index)", clipId: "clip", kind: .freeze, start: range.0, end: range.1)
        }
        request.effects = ClipEffectsRenderInput(effects: freezes, soundURLs: [:])
        let export = try #require(try await CompositionBuilder().build(request).scene)
        try await export.prepare()
        var previewRequest = request
        previewRequest.forPreview = true
        let preview = try #require(try await CompositionBuilder().build(previewRequest).scene)
        func picture(_ seconds: Double) throws -> Double? {
            guard case .mask(let mask) = try preview.person(atEdited: seconds) else { return nil }
            return mask.frameTime.start.seconds
        }
        let later = try picture(1.35), short = try picture(2.3)
        #expect(later.map { abs($0 - 1.1) < 0.001 } == true, "the later freeze's picture: \(String(describing: later))")
        #expect(short.map { abs($0 - 2.3) < 0.001 } == true, "no hold shorter than a frame: \(String(describing: short))")
    }

    /// A clip longer than its recording's video track shows the track's last picture to its end: under a beat there, the
    /// person stays in front of `under` with that picture's mask instead of vanishing behind it.
    @Test func theLastPictureHeldKeepsItsMask() async throws {
        let shared = try await Shared.one.get()
        var request = try await Self.request(shared.upright, key: String(repeating: "f", count: 64))
        // 4 s of a 3 s recording, the backdrop from 3.2 s to 3.7 s (frames 96 to 110).
        request.plan = EditPlan(sampleRate: 48_000, totalSamples: 192_000, kept: [MediaInterval(startSample: 0, endSample: 192_000)])
        let scene = try #require(request.scene)
        request.scene = SceneRenderInput(sceneId: scene.sceneId, asset: scene.asset, folder: scene.folder, cache: scene.cache, layers: scene.layers,
                                         shape: scene.shape, beats: [SceneBeatTime(id: "backdrop", start: 3.2, end: 3.7)],
                                         groups: [SceneGroup(frames: 96..<111, beats: [SceneBeatTime(id: "backdrop", start: 0, end: 0.5)],
                                                             data: scene.groups[0].data)],
                                         fps: 30, frameCount: 120, width: scene.width, height: scene.height, captions: scene.captions)
        let frames = try await Self.frames(request, [100])
        let held = try #require(frames[100])
        let share = Self.backdropShare(held)
        #expect(share > 0.05 && share < 0.5, "the person in front of the backdrop: \(share)")
        #expect(Self.barShare(held) > 0.99)
    }

    /// A push between two recordings moves two people and no one mask fits both (review 4b, 8): `under` fades out as
    /// under any other cover for the transition, and `front` stays.
    @Test func aTransitionBetweenRecordingsCoversUnder() async throws {
        let shared = try await Shared.one.get()
        var request = try await Self.request(shared.upright, key: Self.upright)
        let outgoing = MediaInterval(startSample: 0, endSample: 72_000), incoming = MediaInterval(startSample: 216_000, endSample: 288_000)
        request.plan = EditPlan(sampleRate: 48_000, totalSamples: 288_000, kept: [outgoing, incoming])
        request.recordings = [
            .init(region: .init(key: Self.upright, label: "A", colourIndex: 0, offsetSamples: 0, durationSamples: 144_000, gainDb: 0, prefix: ""),
                  url: shared.upright),
            .init(region: .init(key: Self.turned, label: "B", colourIndex: 1, offsetSamples: 144_000, durationSamples: 144_000, gainDb: 0, prefix: ""),
                  url: shared.turned),
        ]
        request.spanSources = [Self.upright, Self.turned]
        // The seam at 1.5 s, the push from 1.3 s to 1.7 s (frames 39 to 51).
        request.storyPictureJoins = [.init(kind: .push, seam: 72_000, halfLength: 9_600, requestedHalfLength: 9_600,
                                           outgoing: outgoing, incoming: incoming)]
        let frames = try await Self.frames(request, [30, 45, 60])
        let before = try #require(frames[30]), pushing = try #require(frames[45]), after = try #require(frames[60])
        let shares = [before, pushing, after].map(Self.backdropShare)
        #expect(shares[0] > 0.05 && shares[2] > 0.05, "under around the push: \(shares)")
        #expect(shares[1] < 0.001, "no under during the push: \(shares)")
        #expect([before, pushing, after].allSatisfy { Self.barShare($0) > 0.99 }, "front stays")
    }
}
