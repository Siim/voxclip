import CoreMedia
import Foundation
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// A beat is drawn once, wherever it lands (look change 1): each group of beats is a small scene of its own, from its
/// own frame 0, under a key that knows nothing of its place in the clip.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
struct SceneGroupTests {
    /// The v11 golden project with three separate beats on the `good` page: w2…w3 (frames 15…44), w7…w8 (90…119) and
    /// w12…w14 (165…209), `front` only unless `layers` says so (`behind` holds each beat's own word).
    static func project(asset: String, layers: [ProjectScene.Layer] = [.front]) throws -> Project {
        var project = try ProjectJSON.decode(Data(contentsOf: ScenesFixture.shared.appendingPathComponent("fixtures/scenes/v11-project.voxclip")))
        project.scenes[0].asset = asset
        project.scenes[0].layers = layers
        project.scenes[0].beats = [
            .init(id: "one", name: "One", firstWordId: "w2", lastWordId: "w3"),
            .init(id: "two", name: "Two", firstWordId: "w7", lastWordId: "w8"),
            .init(id: "three", name: "Three", firstWordId: "w12", lastWordId: "w14"),
        ]
        var page = try JSONSerialization.jsonObject(with: ScenesFixture.data("good")) as! [String: Any]
        page["beats"] = [["id": "one", "text": "ONE", "x": 60, "y": 700, "size": 160],
                         ["id": "two", "text": "TWO", "x": 60, "y": 900, "size": 160],
                         ["id": "three", "text": "THREE", "x": 60, "y": 1100, "size": 160]]
        project.scenes[0].variants = ["9:16": try JSONDecoder().decode(JSONValue.self, from: ScenesFixture.json(page))]
        return project
    }

    static func scene(_ project: Project, data: URL) async throws -> SceneFrames {
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: "clip-main")
        let output = OutputSpec(size: PixelSize(width: 540, height: 960), fps: 30, videoBitrate: 1)
        let input = try #require(SceneRenderInput.resolve(project: project, clipID: "clip-main", timeline: timeline, speed: ClipSpeedTiming(speed: 1),
                                                          output: output, dataRoot: data))
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 48_000, kept: [MediaInterval(startSample: 0, endSample: 48_000)])
        var request = RenderRequest(sourceURL: URL(fileURLWithPath: "/nowhere.mov"), plan: plan, output: output)
        if input.layers != [.front] {
            // `behind` goes behind a person: the composite tests' recording gives the masks.
            request.sourceURL = try await SceneCompositeTests.Shared.one.get().video
            request.sourceContentKey = SceneCompositeTests.contentKey
        }
        request.scene = input
        return try #require(try await SceneFrames.make(request))
    }

    static func dataFolder() throws -> (URL, String) {
        let data = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
        let digest = try assets.store(ScenesFixture.page("good"))
        try assets.allow(digest)
        return (data, digest)
    }

    /// A scene holds its keys before anything reads them (review 4b, 14): while eviction is removing one, opening a
    /// composition that needs it waits until that is done, so it finds the key whole or gone, never half removed.
    @Test func openingASceneWaitsForAnEvictionOfItsKey() async throws {
        let (data, digest) = try Self.dataFolder()
        let project = try Self.project(asset: digest)
        let key = try #require(try await Self.scene(project, data: data).keys.first).value
        let registry = SceneFrameStore(cache: data.appendingPathComponent("Cache", isDirectory: true)).keysInUse
        await registry.beginEviction()
        #expect(registry.claim(key, unless: []))
        let opened = Mutex(false)
        let opening = Task {
            let scene = try await Self.scene(project, data: data)
            opened.withLock { $0 = true }
            return scene
        }
        try await Task.sleep(for: .seconds(1))
        #expect(!opened.withLock { $0 }, "it waits while its key is being removed")
        registry.endClaim()
        registry.endEviction()
        let scene = try await opening.value
        #expect(scene.store.isRetained(key))
    }

    /// The recording's person masks are held the same way: opening a scene with `behind` waits while eviction removes the
    /// recording's cache entry.
    @Test func openingASceneWaitsForAnEvictionOfItsRecording() async throws {
        let (data, _) = try Self.dataFolder()
        let request = try await SceneCompositeTests.request(layers: [.behind, .front], dataFolder: data)
        let registry = CacheKeyRegistry.shared(cache: data.appendingPathComponent("Cache", isDirectory: true))
        await registry.beginEviction()
        #expect(registry.claim(SceneCompositeTests.contentKey, unless: []))
        let opened = Mutex(false)
        let opening = Task {
            let scene = try await SceneFrames.make(request)
            opened.withLock { $0 = true }
            return scene
        }
        try await Task.sleep(for: .seconds(1))
        #expect(!opened.withLock { $0 }, "it waits while the recording's entry is being removed")
        registry.endClaim()
        registry.endEviction()
        _ = try await opening.value
        #expect(registry.isLeased(SceneCompositeTests.contentKey))
    }

    @Test func aCutDrawsOnlyTheGroupItChanges() async throws {
        let (data, digest) = try Self.dataFolder()
        // `behind` too: each beat's own word is there, so a wrong word or a swapped group shows in the comparison below.
        let project = try Self.project(asset: digest, layers: [.behind, .front])
        let first = try await Self.scene(project, data: data).prepare()
        #expect(first.framesDrawn == 30 + 30 + 45 && first.groupsDrawn == 3, "\(first)")
        func after(_ edit: (inout Project) -> Void) async throws -> ScenePrepareStats {
            var edited = project
            edit(&edited)
            return try await Self.scene(edited, data: data).prepare()
        }
        let before = try await after { $0.edits.cutWordIds = ["w1"] }
        let between = try await after { $0.edits.cutWordIds = ["w5"] }
        let story = try await after {
            $0.edits.clips[0].parts = [ClipPart(id: "back", startWordId: "w9", endWordId: "w15"), ClipPart(id: "front", startWordId: "w1", endWordId: "w8")]
        }
        let inside = try await after { $0.edits.cutWordIds = ["w13"] }
        #expect(before.framesDrawn == 0 && between.framesDrawn == 0 && story.framesDrawn == 0, "\(before) \(between) \(story)")
        #expect(inside.framesDrawn == 30 && inside.groupsDrawn == 1, "the third beat, w12 and w14: \(inside)")
        // The cache after all that is a fresh drawing, byte for byte.
        var cut = project
        cut.edits.cutWordIds = ["w13"]
        let (fresh, _) = try Self.dataFolder()
        let kept = try await Self.scene(cut, data: data), new = try await Self.scene(cut, data: fresh)
        try await new.prepare()
        #expect(kept.keys == new.keys)
        var compared = 0
        for (group, key) in zip(kept.input.groups, kept.keys) {
            for layer in key.layers {
                for frame in 0..<group.frames.count {
                    let a = kept.store.frame(key, layer, frame), b = new.store.frame(key, layer, frame)
                    #expect(a.stored != nil && a == b, "group \(group.frames) \(layer) frame \(frame)")
                    compared += 1
                }
            }
        }
        #expect(compared == 180)
        // The groups draw different words: comparing them proves which group is which.
        let words = kept.keys.map { kept.store.frame($0, .behind, 10) }
        #expect(words.allSatisfy { $0.stored != nil && $0 != .frame(.empty) })
        for i in words.indices { for j in words.indices where i < j { #expect(words[i] != words[j], "groups \(i) and \(j) draw the same") } }
        let opens = first.sessionOpenSeconds
        print(String(format: "a session per group: %d opens, %.2f s median, %.2f s max; %d frames in %.1f s; load %@",
                     opens.count, median(opens), opens.max() ?? 0, first.framesDrawn, first.seconds, SceneDrawTests.load()))
    }

    /// Look change 4: a page that breaks a limit gives the clip back, captions and all, for every composition of its group.
    @Test func aPageThatBreaksALimitGivesTheClipBack() async throws {
        let data = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: data.appendingPathComponent("Scenes", isDirectory: true))
        let digest = try assets.store(ScenesFixture.page("runaway"))
        try assets.allow(digest)
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 48_000, kept: [MediaInterval(startSample: 0, endSample: 48_000)])
        var request = RenderRequest(sourceURL: URL(fileURLWithPath: "/nowhere.mov"), plan: plan,
                                    output: OutputSpec(size: PixelSize(width: 540, height: 960), fps: 30, videoBitrate: 1))
        request.forPreview = true
        request.scene = SceneRenderInput(sceneId: "scene-1", asset: digest, folder: SceneRenderInput.folder(asset: digest, dataRoot: data),
                                         cache: data.appendingPathComponent("Cache", isDirectory: true), layers: [.front], shape: .portrait,
                                         beats: [SceneBeatTime(id: "b", start: 0, end: 0.2)],
                                         groups: [SceneGroup(frames: 0..<6, beats: [SceneBeatTime(id: "b", start: 0, end: 0.2)],
                                                             data: ScenesFixture.json(["mode": "loop"]))],
                                         fps: 30, frameCount: 30, width: 1080, height: 1920, captions: .hidden)
        let scene = try #require(try await SceneFrames.make(request))
        #expect(scene.problem == nil && scene.hidesCaptions(at: CMTime(value: 3, timescale: 30), size: CGSize(width: 540, height: 960)))
        await #expect { try await scene.prepare(still: 3) } throws: { error in
            guard case VoxClipError.exportFailed(let words) = error else { return false }
            return words == "At frame 3, seek used more than 1 s of processor time. VoxClip stopped the page."
        }
        let again = try #require(try await SceneFrames.make(request))
        for s in [scene, again] {
            #expect(s.problem == "At frame 3, seek used more than 1 s of processor time. VoxClip stopped the page.")
            #expect(!s.hidesCaptions(at: CMTime(value: 3, timescale: 30), size: CGSize(width: 540, height: 960)))
        }
    }
}
