import Foundation

/// One change to a clip's scene (scene plan 4b, decision 9). Each is one step of Undo: the editor applies it with
/// `ProjectScenes.apply` and replaces its project under the returned name, as it does a title's edit, so Undo, Redo,
/// saving, autosave and Revert treat a scene as they treat titles. Removing the clip removes its scene in the same step;
/// Undo brings both back. The chat (package 5), the screens (package 7) and `voxclip-cli scene` use these.
public enum SceneEdit: Sendable, Equatable {
    /// A scene for a clip that has none (the scene's `clipId`).
    case add(ProjectScene)
    /// Another scene in place of the clip's own: another page, other beats or other data.
    case replace(ProjectScene)
    /// The page's data for one shape (`scene.json` without the times); nil takes that shape's variant away.
    case setVariant(clipId: String, shape: ClipShape, data: JSONValue?)
    /// Switches the clip's scene on or off; off, the clip renders as without it.
    case setEnabled(clipId: String, enabled: Bool)
    /// Takes the clip's scene away.
    case remove(clipId: String)
}

/// Why a scene edit can't be made, in words for the screen.
public struct SceneEditRefusal: Error, Equatable, CustomStringConvertible, Sendable {
    public let copy: String
    public init(_ copy: String) { self.copy = copy }
    public var description: String { copy }
}

extension ProjectScenes {
    /// `edit` made on `project`, with the name of its Undo step. The result passes the checks a project file does (the
    /// limits, one scene per clip, the clip there); an edit that changes nothing returns `project` itself. Refused in
    /// words: no such clip, a clip that has a scene already or none, beats naming words the transcript doesn't have, or a
    /// scene the file rules refuse (the reason with its place, as a damaged file would say it).
    public static func apply(_ edit: SceneEdit, to project: Project) throws -> (project: Project, undoName: String) {
        var result = project
        let name: String
        func index(_ clipId: String) throws -> Int {
            guard let i = result.scenes.firstIndex(where: { $0.clipId == clipId }) else { throw SceneEditRefusal("This clip has no graphics.") }
            return i
        }
        switch edit {
        case .add(let scene):
            try check(clipOf: scene, in: project)
            guard Self.scene(of: scene.clipId, in: project) == nil else { throw SceneEditRefusal("This clip has graphics already.") }
            result.scenes.append(scene)
            name = "Add graphics"
        case .replace(let scene):
            try check(clipOf: scene, in: project)
            result.scenes[try index(scene.clipId)] = scene
            name = "Replace graphics"
        case .setVariant(let clipId, let shape, let data):
            let i = try index(clipId)
            if let data {
                if let problem = beatsProblem(result.scenes[i], shape: shape.rawValue, data: data) { throw SceneEditRefusal(problem) }
                result.scenes[i].variants[shape.rawValue] = data
            } else { result.scenes[i].variants.removeValue(forKey: shape.rawValue) }
            name = "Change graphics"
        case .setEnabled(let clipId, let enabled):
            result.scenes[try index(clipId)].enabled = enabled
            name = enabled ? "Turn graphics on" : "Turn graphics off"
        case .remove(let clipId):
            result.scenes.remove(at: try index(clipId))
            name = "Remove graphics"
        }
        guard result != project else { return (project, name) }
        do {
            let wire = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(result.scenes))
            if !result.scenes.isEmpty { try validateWire(wire) }
            try validate(result)
        } catch let error as VoxClipError {
            guard case .projectUnreadable(let reason) = error else { throw error }
            throw SceneEditRefusal("These graphics can't be kept in the project: \(reason).")
        }
        return (result, name)
    }

    /// The scene's clip is in the project, every beat's words are among its recordings' words (the project clock's, a
    /// second recording's prefixed), and each shape's data has its beats.
    private static func check(clipOf scene: ProjectScene, in project: Project) throws {
        guard project.edits.clips.contains(where: { $0.id == scene.clipId }) else { throw SceneEditRefusal("There is no such clip.") }
        for (shape, data) in scene.variants.sorted(by: { $0.key < $1.key }) {
            if let problem = beatsProblem(scene, shape: shape, data: data) { throw SceneEditRefusal(problem) }
        }
        let words = Set(ProjectClock.build(project).words.map(\.id))
        if let beat = scene.beats.first(where: { !words.contains($0.firstWordId) || !words.contains($0.lastWordId) }) {
            throw SceneEditRefusal("The beat \u{201C}\(beat.name)\u{201D} names a word this project doesn't have.")
        }
    }
}
