import AVFoundation
import Foundation
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// When a scene takes VoxClip's captions away (look changes 3 and 4): only in frames inside a beat, and never while the
/// scene can't be shown.
@Suite struct SceneCaptionTests {
    static let size = CGSize(width: 540, height: 960)

    /// A preview's scene for one beat over frames 15…74, `front` only (no masks), captions as given.
    static func scene(captions: ProjectScene.Captions = .hidden, data: URL? = nil, allow: Bool = true, store: Bool = true,
                      extra: [String: Any] = [:], helper: (() throws -> URL)? = nil) async throws -> (SceneFrames, URL) {
        let root = data ?? ScenesFixture.temporary("data")
        let assets = SceneAssets(root: root.appendingPathComponent("Scenes", isDirectory: true))
        let digest = store ? try assets.store(ScenesFixture.page("good")) : try SceneAssets.digest(of: ScenesFixture.page("good"))
        if allow { try assets.allow(digest) }
        var page = try JSONSerialization.jsonObject(with: ScenesFixture.data("good")) as! [String: Any]
        for (k, v) in extra { page[k] = v }
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 144_000, kept: [MediaInterval(startSample: 0, endSample: 144_000)])
        var request = RenderRequest(sourceURL: URL(fileURLWithPath: "/nowhere.mov"), plan: plan,
                                    output: OutputSpec(size: PixelSize(width: 540, height: 960), fps: 30, videoBitrate: 1))
        request.forPreview = true
        request.scene = SceneRenderInput(sceneId: "scene-1", asset: digest, folder: SceneRenderInput.folder(asset: digest, dataRoot: root),
                                         cache: root.appendingPathComponent("Cache", isDirectory: true), layers: [.front], shape: .portrait,
                                         beats: [SceneBeatTime(id: "months", start: 0.5, end: 2.5)],
                                         groups: [SceneGroup(frames: 15..<75, beats: [SceneBeatTime(id: "months", start: 0, end: 2)],
                                                             data: ScenesFixture.json(page))],
                                         fps: 30, frameCount: 90, width: 1080, height: 1920, captions: captions)
        let scene = try await SceneFrames.make(request, helper: helper ?? { try SceneHelper.locate() })
        return (try #require(scene), root)
    }

    static func at(_ frame: Int64) -> CMTime { CMTime(value: frame, timescale: 30) }
}

extension SceneCaptionTests {
    /// Look change 3: hidden captions are hidden only while the graphics show, inside the beat (frames 15…74).
    @Test func hiddenCaptionsOnlyInsideTheBeats() async throws {
        let (hidden, _) = try await Self.scene()
        #expect(hidden.hidesCaptions(at: Self.at(15), size: Self.size) && hidden.hidesCaptions(at: Self.at(74), size: Self.size))
        #expect(!hidden.hidesCaptions(at: Self.at(14), size: Self.size) && !hidden.hidesCaptions(at: Self.at(75), size: Self.size),
                "outside the beat the captions show as always")
        let (shown, _) = try await Self.scene(captions: .shown)
        #expect(!shown.hidesCaptions(at: Self.at(30), size: Self.size))
        #expect(!hidden.hidesCaptions(at: Self.at(30), size: CGSize(width: 960, height: 540)), "no scene in another shape")
    }
}

extension SceneCaptionTests {
    /// Look change 4: a scene that can't be shown takes nothing away; frames on their way are no such reason.
    @Test func aSceneThatCantBeShownTakesNothingAway() async throws {
        let (waiting, data) = try await Self.scene()
        #expect(waiting.problem == nil && waiting.hidesCaptions(at: Self.at(30), size: Self.size), "nothing drawn yet: still hidden inside the beat")
        let (unallowed, _) = try await Self.scene(allow: false)
        #expect(unallowed.problem == "This clip's graphics need your OK before VoxClip draws them.")
        #expect(!unallowed.hidesCaptions(at: Self.at(30), size: Self.size) && unallowed.frame(at: Self.at(30), size: Self.size) == nil)
        await #expect(throws: VoxClipError.exportFailed("This clip's graphics need your OK before VoxClip draws them.")) { try await unallowed.prepare() }
        // The folder changed, then gone.
        let folder = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true)).folder(try SceneAssets.digest(of: ScenesFixture.page("good")))
        try Data("changed".utf8).write(to: folder.appendingPathComponent("note.txt"))
        let (changed, _) = try await Self.scene(data: data, store: false)
        #expect(changed.problem == "The scene's files changed since it was made." && !changed.hidesCaptions(at: Self.at(30), size: Self.size))
        try FileManager.default.removeItem(at: folder)
        let (gone, _) = try await Self.scene(data: data, store: false)
        #expect(gone.problem == "The scene's files are not on this Mac." && !gone.hidesCaptions(at: Self.at(30), size: Self.size))
        // The helper unavailable.
        let (noHelper, _) = try await Self.scene(helper: { throw SceneError.helperUnavailable("there is no voxclip-scene here.") })
        #expect(noHelper.problem == "The scene helper could not start: there is no voxclip-scene here." && !noHelper.hidesCaptions(at: Self.at(30), size: Self.size))
        // A page that broke a limit, for every composition of its group.
        let (broke, _) = try await Self.scene(extra: ["case": "broken"])
        SceneFrames.noteBroken(broke.keys[0], .seekTimeout(frame: 3, seconds: 1))
        let (again, _) = try await Self.scene(extra: ["case": "broken"])
        for scene in [broke, again] {
            #expect(scene.problem == "At frame 3, seek used more than 1 s of processor time. VoxClip stopped the page.")
            #expect(!scene.hidesCaptions(at: Self.at(30), size: Self.size))
        }
        #expect(waiting.problem == nil, "another group's page is not affected")
    }
}
