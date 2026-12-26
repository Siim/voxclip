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
