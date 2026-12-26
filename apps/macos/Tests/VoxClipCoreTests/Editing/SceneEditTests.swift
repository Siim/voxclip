import Foundation
import Testing
@testable import VoxClipCore

/// A clip's scene through edits (scene plan 4b, step 5): it goes wherever its clip goes, and a project never holds a scene
/// for a clip it doesn't have, because such a file would not open again.
@Suite(.offlineFixtures) struct SceneEditTests {
    /// The v11 golden project: a scene on `clip-main` (beats w2…w4 and w9…w12, variants 9:16 and 16:9).
    static func golden() throws -> Project { try JSONProjectStore.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip")) }

    @Test func aNewTranscriptTakesTheScenesWithTheClips() throws {
        var project = try Self.golden()
        #expect(!project.scenes.isEmpty)
        project.replaceTranscript(try #require(project.transcript))
        #expect(project.edits.clips.isEmpty && project.scenes.isEmpty, "the scenes named the old words and clips")
        // And the file opens again.
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(project)).scenes.isEmpty)
    }

    @Test func aSceneWhoseClipIsGoneIsDroppedWhenSavedAndOpened() throws {
        var project = try Self.golden()
        // A clip removed by a path that knows about everything a clip owns but its scene.
        project.edits.clips.removeAll { $0.id == "clip-main" }
        project.clipEffects.removeAll { $0.clipId == "clip-main" }
        project.clipControls.removeAll { $0.clipId == "clip-main" }
        project.music.removeAll { $0.clipId == "clip-main" }
        project.motionCues.removeAll { $0.clipID == "clip-main" }
        if project.edits.activeClipId == "clip-main" { project.edits.activeClipId = nil }
        let cleaned = JSONProjectStore.cleanReferences(project)
        #expect(cleaned.project.scenes.isEmpty)
        #expect(cleaned.warnings.contains("Dropped 1 invalid scene reference(s)"), "\(cleaned.warnings)")
        let saved = try JSONProjectStore.encode(project)
        #expect(try JSONProjectStore.decode(saved).scenes.isEmpty, "saved without it, so it opens again")
    }
}
