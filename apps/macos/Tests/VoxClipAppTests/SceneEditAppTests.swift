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

    /// Undo of cut words gives the scene's first groups back, and with them its first keys (the review's missing tests): a
    /// cut inside a beat, a cut before one and a beat's every word, each one Undo step through the editor.
    @Test func undoOfCutWordsGivesTheFirstGroupsBack() async throws {
        let (_, editor, undo, _) = try await open()
        defer { editor.close() }
        func groups() throws -> [SceneGroup] {
            let project = editor.project
            return try #require(try SceneRenderInput.resolve(project: project, clipID: "clip-main",
                                                              output: ExportFingerprint.output(project, clipID: "clip-main"),
                                                              dataRoot: URL(fileURLWithPath: "/data"))).groups
        }
        let first = try groups()
        #expect(first.count == 2)
        for cut in [["w10"], ["w6"], ["w9", "w10", "w11", "w12"]] {
            editor.selectedWordIDs = Set(cut)
            step(undo) { editor.cutSelection() }
            #expect(try groups() != first, "\(cut) changes the drawing")
            undo.undo()
            #expect(try groups() == first, "\(cut): Undo gives the first groups, so the first keys")
        }
    }

    /// An export knows its scene (review 4b, cause 7): the fingerprint holds the scene as this render draws it (digest,
    /// layers, captions, the shape's data and groups), so any change to that says "Edited since export". A scene that
    /// doesn't draw (off, or no variant for the render's shape) leaves the fingerprint of a project that never had one,
    /// so exports from before scenes stay current; another clip and another shape's data don't move it.
    @Test func anExportsFingerprintHoldsTheSceneItDraws() throws {
        let project = try JSONProjectStore.decode(Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/scenes/v11-project.voxclip")))
        #expect(project.export.aspect == .portrait && project.scenes.first?.clipId == "clip-main")
        func value(_ project: Project, _ clip: String = "clip-main") throws -> String {
            try ExportFingerprint.value(project, target: .clip(clip))
        }
        func edited(_ change: (inout ProjectScene) throws -> Void) rethrows -> Project {
            var copy = project
            try change(&copy.scenes[0])
            return copy
        }
        func replacing(_ shape: String, _ old: String, _ new: String) throws -> (inout ProjectScene) throws -> Void {
            { scene in
                let text = String(decoding: try JSONEncoder().encode(scene.variants[shape]), as: UTF8.self)
                #expect(text.contains(old))
                scene.variants[shape] = try JSONDecoder().decode(JSONValue.self, from: Data(text.replacingOccurrences(of: old, with: new).utf8))
            }
        }
        let base = try value(project), other = try value(project, "clip-two")
        var never = project; never.scenes = []
        let none = try value(never)
        #expect(base != none)
        let changes: [(String, Project)] = try [
            ("text", edited(replacing("9:16", "WE MADE IT", "WE DID IT"))),
            ("layers", edited { $0.layers = [.front] }),
            ("captions", edited { $0.captions = .hidden }),
            ("digest", edited { $0.asset = String(repeating: "0", count: 64) }),
            ("beat end", edited { $0.beats[1].endOffset = 0.9 }),
        ]
        for (name, changed) in changes {
            #expect(try value(changed) != base, "\(name)")
            #expect(try value(changed, "clip-two") == other, "\(name)")
        }
        // What this render doesn't draw doesn't count: the other shape's data, a scene that is off, one without this shape.
        #expect(try value(edited(replacing("16:9", "WE MADE IT", "WE DID IT"))) == base)
        #expect(try value(edited { $0.enabled = false }) == none)
        #expect(try value(edited { $0.variants["9:16"] = nil }) == none)
    }
}
#endif
