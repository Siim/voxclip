import Foundation
import VoxClipCore

extension EditorModel {
    /// Makes one change to a clip's scene as one step of Undo (scene plan 4b, decision 9; `SceneEdit`), through the same
    /// path as a title's edit, so saving, autosave and Revert treat it alike. The preview then draws the new graphics,
    /// and Undo shows the old ones at once from the cache. False, with the reason in `sceneEditRefusal` and announced,
    /// when the edit can't be made; true when it was made or changed nothing. The chat (package 5) and the screens
    /// (package 7) call this; storing a scene's folder and this Mac's OK for it come first (`SceneAssets`).
    @discardableResult func applySceneEdit(_ edit: SceneEdit) -> Bool {
        guard capabilities.edit else {
            sceneEditRefusal = "This project can't be edited now."
            return false
        }
        do {
            let result = try ProjectScenes.apply(edit, to: project)
            sceneEditRefusal = nil
            guard result.project != project else { return true }
            guard replace(result.project, name: result.undoName) != nil else {
                sceneEditRefusal = "This project can't be edited now."
                return false
            }
            announce(result.undoName)
            return true
        } catch let refusal as SceneEditRefusal {
            sceneEditRefusal = refusal.copy
            announce(refusal.copy)
            return false
        } catch {
            sceneEditRefusal = "\(error)"
            announce("\(error)")
            return false
        }
    }
}
