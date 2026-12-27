import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// Review 5, cause 5: a graphics-only row from the chat refreshes the open clip's picture, as any edit of it does: adding a
/// page, editing it, and undoing and redoing that edit, with nothing else changed.
@Suite(.offlineFixtures) @MainActor struct AgentScenePreviewTests {
    @Test func aPageAddedEditedUndoneAndRedoneRefreshesThePreview() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vx-scene-preview-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let project = try ProjectJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("scenes/v11-project.voxclip")))
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true
        editor.refresh()
        try #require(editor.setScope("clip-two"))
        editor.cancelPendingPreviewUpdate()

        let scene = ProjectScene(id: "scene-2", clipId: "clip-two", title: "Hours", asset: String(repeating: "a", count: 64), layers: [.front],
                                 captions: .shown, beats: [.init(id: "hours", name: "Hours", firstWordId: "w7", lastWordId: "w8")],
                                 variants: ["9:16": .object(["beats": .array([.object(["id": .string("hours"), "text": .string("HOURS")])])])])
        let added = try ProjectScenes.apply(.add(scene), to: editor.project).project
        var longer = scene
        longer.variants["9:16"] = .object(["beats": .array([.object(["id": .string("hours"), "text": .string("HOURS SAVED")])])])
        let edited = try ProjectScenes.apply(.replace(longer), to: added).project

        // As the chat applies its rows, their Undo and their Redo (`AgentChatViewModel.update`).
        for (next, step) in [(added, "adding a page"), (edited, "editing it"), (added, "Undo"), (edited, "Redo")] {
            let before = editor.previewRevision
            editor.replace(next, name: "Chat proposal", fromAgentChat: true)
            #expect(editor.project.scenes == next.scenes, "\(step)")
            #expect(editor.previewRevision > before, "\(step) refreshes the picture")
        }
    }
}
