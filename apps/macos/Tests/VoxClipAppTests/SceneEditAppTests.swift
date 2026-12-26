#if DEBUG
import AppKit
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// A clip's scene in the editor (scene plan 4b, step 5): each change is one Undo step through the editor's own edit path,
/// removing the clip takes the scene and Undo brings both back, and saving and reading the project again (Revert, an
/// open) keep it as it is.
@Suite("Scene edits", .serialized, .offlineFixtures)
@MainActor struct SceneEditAppTests {
    private func open() async throws -> (WorkspaceShell, EditorModel, UndoManager, VoxClipDocument) {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        app.loadCatalogue()
        var project = try JSONProjectStore.decode(Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/scenes/v11-project.voxclip")))
        project.id = "6a1f3c52-8a59-4c0e-9d1b-2f8e7c4a6b40"
        let document = VoxClipDocument(project: project, demo: true)
        let shell = WorkspaceShell(app: app)
        await shell.attachForTesting(document, selection: .clip("clip-main"))
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        let undo = UndoManager(); undo.groupsByEvent = false; editor.undoManager = undo
        return (shell, editor, undo, document)
    }

    /// `body` as one Undo group, as one event of the app makes it.
    private func step<T>(_ undo: UndoManager, _ body: () -> T) -> T {
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        return body()
    }

    @Test func aSceneEditIsOneUndoStepAndItsClipTakesItAlong() async throws {
        let (_, editor, undo, document) = try await open()
        defer { editor.close() }
        let golden = editor.project.scenes
        #expect(!golden.isEmpty)
        #expect(step(undo) { editor.applySceneEdit(.setEnabled(clipId: "clip-main", enabled: false)) })
        #expect(editor.project.scenes.first?.enabled == false && undo.undoActionName == "Turn graphics off")
        undo.undo()
        #expect(editor.project.scenes == golden)
        undo.redo()
        #expect(editor.project.scenes.first?.enabled == false)
        undo.undo()
        #expect(!undo.canUndo)
        // Refused: it says why and leaves no Undo step.
        // (No group around it: a refused edit registers nothing, and an empty group would itself be an Undo step.)
        #expect(!editor.applySceneEdit(.remove(clipId: "clip-two")))
        #expect(editor.sceneEditRefusal == "This clip has no graphics." && !undo.canUndo)
        // Removing the clip takes its scene in the same step; Undo brings both back.
        step(undo) { editor.removeClip("clip-main") }
        #expect(!editor.project.edits.clips.contains { $0.id == "clip-main" } && editor.project.scenes.isEmpty)
        undo.undo()
        #expect(editor.project.edits.clips.contains { $0.id == "clip-main" } && editor.project.scenes == golden)
        // Saved and read again, as Revert and an open read it: the changed scene, as it was saved.
        #expect(step(undo) { editor.applySceneEdit(.setVariant(clipId: "clip-main", shape: .landscape, data: nil)) })
        let changed = editor.project.scenes
        #expect(changed.first?.shapes == [.portrait] && undo.undoActionName == "Change graphics")
        let saved = try JSONProjectStore.encodeForSave(editor.project)
        try document.read(from: saved, ofType: "com.voxclip.project")
        #expect(document.project.scenes == changed)
    }
}
#endif
