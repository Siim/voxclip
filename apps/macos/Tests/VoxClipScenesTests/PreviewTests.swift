@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// A scene in the preview (scene plan 4b, step 4): the player keeps it through every kind of update, says what it lacks,
/// draws after edits go quiet and only while paused, the playhead first, and shows a paused frame as soon as it is drawn.
/// The recording is the composite tests' (made from an approved generated photo).
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
@MainActor struct ScenePreviewTests {
    /// The scenes of the instructions the player's item composes with.
    static func scenes(_ controller: PreviewPlayerController) -> [SceneFrames?] {
        (controller.player.currentItem?.videoComposition?.instructions ?? []).compactMap { $0 as? RenderInstruction }.map(\.scene)
    }

    /// A caption-only edit reuses the composition, and the scene stays in it; a changed scene builds a new item.
    @Test func everyUpdateKeepsTheScene() async throws {
        var request = try await SceneCompositeTests.request(layers: [.front])
        let controller = PreviewPlayerController()
        defer { controller.close() }
        try await controller.load(request)
        let first = try #require(Self.scenes(controller).first ?? nil)
        let item = controller.player.currentItem
        request.placement = CaptionPosition(x: 0.5, y: 0.3)
        try await controller.update(request, debounce: .zero)
        #expect(controller.player.currentItem === item, "a caption-only edit reuses the item")
        #expect(!Self.scenes(controller).isEmpty && Self.scenes(controller).allSatisfy { $0 === first }, "and keeps its scene")
        // Another colour in the scene's data is another scene: a new item with new keys.
        var changed = try await SceneCompositeTests.request(layers: [.front], data: ["run": "update"])
        changed.placement = request.placement
        try await controller.update(changed, debounce: .zero)
        #expect(controller.player.currentItem !== item)
        let next = try #require(Self.scenes(controller).first ?? nil)
        #expect(next.keys != first.keys)
    }
}
