import CoreGraphics
import CoreMedia
import Foundation
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// An export never leaves a graphic out quietly (review 4b, 5 and 11): the silent way out is the preview's only. An export,
/// a cover and the chat's finished frames have every layer or fail in words, whatever another preview or export found out
/// meanwhile; what a render prepared itself counts.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
struct SceneExportCompleteTests {
    static let size = CGSize(width: CGFloat(SceneCompositeTests.size.width), height: CGFloat(SceneCompositeTests.size.height))

    /// A fresh data folder with the `good` page, allowed: nothing drawn yet.
    static func data() throws -> URL {
        let root = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: root.appendingPathComponent("Scenes", isDirectory: true))
        try assets.allow(try assets.store(ScenesFixture.page("good")))
        return root
    }

    /// The bytes of `image`, drawn into tight BGRA rows.
    static func bytes(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4 * image.width * image.height)
        try bytes.withUnsafeMutableBytes { target in
            let graphics = try #require(CGContext(data: target.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: 4 * image.width, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            graphics.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    /// Pixels of rows `rows` (of a 540-wide picture) that differ by more than 2 in a channel.
    static func differing(_ a: [UInt8], _ b: [UInt8], rows: Range<Int>) -> Int {
        let w = SceneCompositeTests.size.width
        var n = 0
        for y in rows { for x in 0..<w { let i = (y * w + x) * 4; if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 2 }) { n += 1 } } }
        return n
    }

    /// A preview of the same graphics breaks a limit after the export prepared them: every preview leaves them out, the
    /// export keeps its layers. An export whose folder was missing when its composition was built and is back before it
    /// prepares draws and keeps them too.
    @Test func aPreparedExportKeepsEveryLayerWhateverOthersFound() async throws {
        let data = try Self.data()
        let request = try await SceneCompositeTests.request(layers: [.front], dataFolder: data)
        let at = CMTime(value: 40, timescale: 30)
        let export = try #require(try await SceneFrames.make(request))
        try await export.prepare()
        var previewRequest = request
        previewRequest.forPreview = true
        let preview = try #require(try await SceneFrames.make(previewRequest))
        #expect(export.frame(at: at, size: Self.size) == 40 && preview.frame(at: at, size: Self.size) == 40)
        let key = export.keys[0]
        SceneFrames.noteBroken(key, .sceneMemory(megabytes: 900, limit: 512))
        defer { SceneFrames.forgetBroken(key) }
        #expect(preview.frame(at: at, size: Self.size) == nil, "the preview leaves them out and says why")
        #expect(export.frame(at: at, size: Self.size) == 40, "the prepared export keeps them")
        #expect(export.hidesCaptions(at: at, size: Self.size) == (request.scene?.captions == .hidden), "and its captions as with them")

        // The folder is away while the composition is built, back before it prepares.
        let fresh = try Self.data()
        let late = try await SceneCompositeTests.request(layers: [.front], dataFolder: fresh)
        let folder = try #require(late.scene).folder, away = folder.appendingPathExtension("away")
        try FileManager.default.moveItem(at: folder, to: away)
        let built = try #require(try await SceneFrames.make(late))
        try FileManager.default.moveItem(at: away, to: folder)
        SceneFrames.forgetBroken(key)
        try await built.prepare()
        #expect(built.frame(at: at, size: Self.size) == 40, "drawn and kept: \(built.problem ?? "")")
    }

    /// A folder that comes back between the composition and its drawing (second review, B), with `under`: the export
    /// opens the person's masks anyway, so the speaker stays in front of the graphic instead of under it.
    @Test func aFolderThatComesBackKeepsThePersonsMask() async throws {
        let fresh = try Self.data()
        var late = try await SceneCompositeTests.request(layers: [.under, .front], dataFolder: fresh)
        late.sourceContentKey = String(repeating: "8", count: 64)
        let folder = try #require(late.scene).folder, away = folder.appendingPathExtension("away")
        try FileManager.default.moveItem(at: folder, to: away)
        let built = try #require(try await SceneFrames.make(late))
        try FileManager.default.moveItem(at: away, to: folder)
        try await built.prepare()
        guard case .mask = try built.person(atEdited: 1.5) else { Issue.record("no mask: the graphic would cover the speaker"); return }
    }

    /// The chat's finished frames draw what the cache lacks, as a marked frame does (review 4b, 11): with a cold cache the
    /// frame inside a beat has its graphic, from an export's render and from a preview's.
    @Test func theChatsFinishedFrameDrawsWhatItLacks() async throws {
        var plainRequest = try await SceneCompositeTests.request(layers: [.front], dataFolder: try Self.data())
        plainRequest.scene = nil
        let plainGraph = try await CompositionBuilder().build(plainRequest, pictureOnly: true)
        let plain = try Self.bytes(try await ClipStillFrame.capture(plainGraph, renderedSeconds: 40.0 / 30).finished())
        for forPreview in [false, true] {
            var request = try await SceneCompositeTests.request(layers: [.front], dataFolder: try Self.data())
            request.forPreview = forPreview
            let graph = try await CompositionBuilder().build(request, pictureOnly: true)
            let still = try await ClipStillFrame.capture(graph, renderedSeconds: 40.0 / 30)
            let finished = try Self.bytes(try await still.finished())
            #expect(Self.differing(finished, plain, rows: 850..<900) > 1_000, "the title shows (preview \(forPreview))")
            withExtendedLifetime(graph) {}
        }
    }

    /// The face check composes without the scene: it looks for the speaker, and graphics not drawn yet never stop it.
    @Test func theFaceCheckLooksAtTheSpeakerWithoutTheScene() async throws {
        var request = try await SceneCompositeTests.request(layers: [.front], dataFolder: try Self.data())
        request.effects = ClipEffectsRenderInput(effects: [
            ClipEffect(id: "fx-title-1", clipId: "clip-main", kind: .title, start: 0.5, end: 2.5, text: "Over the graphics", position: .center),
        ], soundURLs: [:])
        let project = try SceneGroupTests.project(asset: try #require(request.scene).asset)
        _ = try await TextOverFaceCheck.lines(project: project, clipID: "clip-main") { [request] _, _ in request }
    }

    /// A recording whose person masks can't be kept in the cache: the preview says so instead of leaving the graphics out
    /// without a word, and an export fails with the same words.
    @Test func aMaskFolderThatCantBeMadeIsSaid() async throws {
        let data = try Self.data()
        let cache = data.appendingPathComponent("Cache", isDirectory: true)
        let root = try CacheStore(cache: cache).entryDirectory(contentKey: SceneCompositeTests.contentKey).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a folder".utf8).write(to: root)
        var request = try await SceneCompositeTests.request(layers: [.behind, .front], dataFolder: data)
        let words = "The person masks of this recording can't be kept in the cache."
        await #expect(throws: VoxClipError.exportFailed(words)) { _ = try await SceneFrames.make(request) }
        request.forPreview = true
        let preview = try #require(try await SceneFrames.make(request), "the preview keeps the scene to say why")
        #expect(preview.problem == words)
    }
}
