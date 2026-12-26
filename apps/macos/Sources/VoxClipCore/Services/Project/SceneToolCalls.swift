import Foundation

/// A picture `write_scene` may copy into a page: one the clip or project already has (scene plan package 5, decision 2).
/// The model sees only these fields: never a source name or a path.
public struct ScenePictureChoice: Sendable, Equatable {
    /// `own`: the creator's own picture or a screenshot (a context-demo still); `illustration`: one VoxClip made.
    public enum Kind: String, Sendable { case own, illustration }
    public let id: String
    public let kind: Kind
    public let width: Int
    public let height: Int
    public init(id: String, kind: Kind, width: Int, height: Int) { self.id = id; self.kind = kind; self.width = width; self.height = height }
}

/// A page to make: its text files, the pictures and fonts to copy in, and the scene as the project will hold it.
public struct SceneDraft: Sendable, Equatable {
    public struct Picture: Sendable, Equatable { public let id: String; public let name: String }
    public struct Font: Sendable, Equatable {
        /// The bundled file, relative to the shared fonts folder.
        public let file: String
        public let name: String
    }
    /// What the checker runs: every frame and value, or (an edit that changed no page file) the frames of these beats only,
    /// with no value changed one by one.
    public enum Check: Sendable, Equatable { case everything, beats(Set<String>) }

    /// The stored folder an edit starts from; nil for a new page.
    public var base: String?
    /// Text files to write, by name, over the base's.
    public var files: [String: String]
    public var pictures: [Picture]
    public var fonts: [Font]
    /// The scene, its `asset` still the base's (or empty for a new page).
    public var scene: ProjectScene
    public var check: Check
}

/// What the host made of a draft: its folder's digest, stored and allowed on this Mac, or the checker's report.
public enum SceneMade: Sendable, Equatable {
    case made(digest: String, report: String)
    case refused(report: String)
}

/// What the scene tools need from the app around them: stored folders, the clip's pictures and the checker. Media
/// implements it (`SceneToolHost`); one function makes every page, for the chat and the command line alike.
public struct HarnessSceneHost: Sendable {
    /// The text files of a stored folder, by name.
    public var files: @Sendable (_ digest: String) throws -> [String: Data]
    /// The pictures a clip may use.
    public var pictures: @Sendable (_ project: Project, _ clipID: String) async throws -> [ScenePictureChoice]
    /// Checks the draft on every shape it has data for; when nothing is wrong, stores the folder and allows it on this Mac.
    public var make: @Sendable (_ draft: SceneDraft, _ project: Project) async throws -> SceneMade

    public init(files: @escaping @Sendable (String) throws -> [String: Data],
                pictures: @escaping @Sendable (Project, String) async throws -> [ScenePictureChoice],
                make: @escaping @Sendable (SceneDraft, Project) async throws -> SceneMade) {
        self.files = files; self.pictures = pictures; self.make = make
    }
}

extension SceneTools {
    /// What a scene or music tool answers, and the project it makes (write and edit), not saved yet.
    public struct Answer: Sendable {
        public let result: JSONValue
        public let project: Project?

        /// The answer as a harness tool's result, for the command line and its stdio server.
        package var harness: HarnessResult {
            guard case .object(let fields) = result else { return HarnessResult([:]) }
            return HarnessResult(fields)
        }
    }

    /// A text file part of `read_scene`: 64 KB.
    package static let partBytes = 65_536
    static let noHost = "VoxClip can't make graphics here."

    /// Answers `tool` on `project`. The arguments are checked first, by the rules Windows shares.
    public static func call(_ tool: SceneTool, arguments: JSONValue, project: Project, shared: SharedResources,
                            host: HarnessSceneHost?) async throws -> Answer {
        try SceneToolArguments.check(tool, arguments)
        guard case .object(let fields) = arguments else { throw HarnessError.invalid("Unexpected or null argument.") }
        switch tool {
        case .sceneGuide:
            return .init(result: try guide(arguments: arguments, shared: shared), project: nil)
        case .readScene:
            guard let host else { throw HarnessError.invalid(noHost) }
            return .init(result: try await read(fields, project: project, host: host), project: nil)
        case .writeScene, .editScene:
            guard let host else { throw HarnessError.invalid(noHost) }
            let clip = try clip(fields, in: project)
            let draft: SceneDraft
            if tool == .writeScene {
                draft = try write(fields, clip: clip, project: project, shared: shared, pictures: try await host.pictures(project, clip.id))
            } else {
                draft = try await edit(fields, clip: clip, project: project, shared: shared, host: host)
            }
            try Task.checkCancellation()
            switch try await host.make(draft, project) {
            case .refused(let report):
                throw HarnessError.invalid(report)
            case .made(let digest, let report):
                var scene = draft.scene
                scene.asset = digest
                var next = project
                if let index = next.scenes.firstIndex(where: { $0.clipId == clip.id }) { next.scenes[index] = scene } else { next.scenes.append(scene) }
                return .init(result: summary(scene, report: report), project: next)
            }
        case .musicFacts, .placeMusicMoment:
            throw HarnessError.invalid(notInChatYet)
        }
    }

    /// The change row's words: "Graphics: 4 moments".
    package static func label(_ scene: ProjectScene) -> String {
        "Graphics: \(scene.beats.count) moment\(scene.beats.count == 1 ? "" : "s")"
    }

    static func summary(_ scene: ProjectScene, report: String) -> JSONValue {
        .object(["sceneId": .string(scene.id), "clipId": .string(scene.clipId), "label": .string(label(scene)),
                 "moments": .number(Double(scene.beats.count)), "shapes": .array(scene.shapes.map { .string($0.rawValue) }),
                 "layers": .array(scene.layers.map { .string($0.rawValue) }), SceneToolArguments.Key.captions.rawValue: .string(scene.captions.rawValue),
                 "check": .string(report)])
    }

    private static func clip(_ fields: [String: JSONValue], in project: Project) throws -> ClipRange {
        guard case .string(let id)? = fields["clipId"], let clip = project.edits.clips.first(where: { $0.id == id }) else {
            throw HarnessError.invalid("clipId: no such clip; read_clips lists them.")
        }
        return clip
    }

    /// The beats as the project holds them, their words checked against the transcript: known, in order, and heard in the clip.
    private static func beats(_ value: JSONValue?, clip: ClipRange, project: Project) throws -> [ProjectScene.Beat] {
        let words = SceneTiming.words(of: project)
        let index = Dictionary(words.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clip.id)
        let pieces = TimelinePieces(timeline).pieces
        return try value?.aiArray.enumerated().map { offset, entry in
            let at = "beats/\(offset)"
            func text(_ key: String) -> String { entry[ai: key].aiString ?? "" }
            guard let first = index[text("firstWordId")] else { throw HarnessError.invalid("\(at)/firstWordId: no such word; read_transcript gives the ids.") }
            guard let last = index[text("lastWordId")] else { throw HarnessError.invalid("\(at)/lastWordId: no such word; read_transcript gives the ids.") }
            guard first <= last else { throw HarnessError.invalid("\(at): lastWordId comes before firstWordId.") }
            guard words[first...last].contains(where: { word in
                word.end > word.start && pieces.contains { $0.source.lowerBound < word.end && word.start < $0.source.upperBound }
            }) else { throw HarnessError.invalid("\(at): none of its words plays in clip \(clip.id).") }
            return ProjectScene.Beat(id: text("id"), name: text("name"), firstWordId: text("firstWordId"), lastWordId: text("lastWordId"),
                                     startOffset: entry[ai: "startOffset"].aiDouble ?? 0, endOffset: entry[ai: "endOffset"].aiDouble ?? 0)
        } ?? []
    }

    private static func pictures(_ value: JSONValue?, choices: [ScenePictureChoice]) throws -> [SceneDraft.Picture] {
        let ids = Set(choices.map(\.id))
        return try (value?.aiArray ?? []).enumerated().map { offset, entry in
            let id = entry[ai: "id"].aiString ?? ""
            guard ids.contains(id) else { throw HarnessError.invalid("pictures/\(offset)/id: no such picture for this clip; read_scene lists them.") }
            return .init(id: id, name: entry[ai: "name"].aiString ?? "")
        }
    }

    /// Fonts by family and weight from the bundled ones (`shared/fonts/fonts.json`, upright only), as their files there.
    private static func fonts(_ value: JSONValue?, shared: SharedResources) throws -> [SceneDraft.Font] {
        guard let entries = value?.aiArray, !entries.isEmpty else { return [] }
        let manifest = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: shared.root.appendingPathComponent("fonts/fonts.json")))
        let bundled = manifest[ai: "fonts"].aiArray.filter { $0[ai: "italic"].aiBool != true }
        return try entries.enumerated().map { offset, entry in
            guard let font = bundled.first(where: { $0[ai: "family"] == entry[ai: "family"] && $0[ai: "weight"].aiInt == entry[ai: "weight"].aiInt }),
                  let file = font[ai: "path"].aiString else {
                throw HarnessError.invalid("fonts/\(offset): no bundled font of that family and weight.")
            }
            let name = entry[ai: "name"].aiString ?? ""
            guard URL(fileURLWithPath: name).pathExtension == URL(fileURLWithPath: file).pathExtension else {
                throw HarnessError.invalid("fonts/\(offset)/name: the bundled file is .\(URL(fileURLWithPath: file).pathExtension).")
            }
            return .init(file: file, name: name)
        }
    }

    private static func write(_ fields: [String: JSONValue], clip: ClipRange, project: Project, shared: SharedResources,
                              pictures choices: [ScenePictureChoice]) throws -> SceneDraft {
        let present = ProjectScenes.scene(of: clip.id, in: project)
        let files = Dictionary(uniqueKeysWithValues: fields["files"]!.aiArray.map { ($0[ai: "name"].aiString!, $0[ai: "text"].aiString!) })
        let layers = fields["layers"]!.aiArray.compactMap { $0.aiString.flatMap(ProjectScene.Layer.init(rawValue:)) }
        let captions = ProjectScene.Captions(rawValue: fields[SceneToolArguments.Key.captions.rawValue]!.aiString!)!
        let scene = ProjectScene(id: present?.id ?? newID(project), clipId: clip.id, title: fields["title"]?.aiString ?? present?.title ?? "Graphics",
                                 asset: "", layers: layers, captions: captions,
                                 beats: try beats(fields["beats"], clip: clip, project: project), variants: fields["data"]!.aiObject!)
        return SceneDraft(base: nil, files: files, pictures: try pictures(fields["pictures"], choices: choices),
                          fonts: try fonts(fields["fonts"], shared: shared), scene: scene, check: .everything)
    }

    private static func edit(_ fields: [String: JSONValue], clip: ClipRange, project: Project, shared: SharedResources,
                             host: HarnessSceneHost) async throws -> SceneDraft {
        guard let present = ProjectScenes.scene(of: clip.id, in: project) else {
            throw HarnessError.invalid("clipId: clip \(clip.id) has no graphics yet; write_scene makes them.")
        }
        var scene = present
        var files: [String: String] = [:]
        if let replace = fields["replace"]?.aiArray, !replace.isEmpty {
            let stored = try host.files(present.asset)
            for (offset, item) in replace.enumerated() {
                let name = item[ai: "file"].aiString ?? ""
                guard let text = files[name] ?? stored[name].map({ String(decoding: $0, as: UTF8.self) }) else {
                    throw HarnessError.invalid("replace/\(offset)/file: no such text file in the page; read_scene lists them.")
                }
                files[name] = try SceneEdit.replace(text, find: item[ai: "find"].aiString ?? "", with: item[ai: "with"].aiString ?? "",
                                                    at: "replace/\(offset)", file: name)
                guard files[name]!.utf8.count <= SceneToolArguments.maximumFileBytes else { throw HarnessError.invalid("replace/\(offset): \(name) would be over 400 KB.") }
            }
        }
        for (offset, item) in (fields["set"]?.aiArray ?? []).enumerated() {
            let shape = item[ai: "shape"].aiString ?? ""
            guard let variant = scene.variants[shape] else { throw HarnessError.invalid("set/\(offset)/shape: the graphics have no \(shape) data.") }
            scene.variants[shape] = try SceneEdit.set(item[ai: "value"], at: item[ai: "pointer"].aiString ?? "", in: variant,
                                                      path: "set/\(offset)", shape: shape)
        }
        if let beats = fields["beats"] { scene.beats = try self.beats(beats, clip: clip, project: project) }
        let pictures = try self.pictures(fields["pictures"], choices: fields["pictures"] == nil ? [] : try await host.pictures(project, clip.id))
        if let captions = fields[SceneToolArguments.Key.captions.rawValue]?.aiString.flatMap(ProjectScene.Captions.init(rawValue:)) { scene.captions = captions }
        try SceneToolArguments.checkData(scene.variants, beats: scene.beats.map(\.id))
        let check: SceneDraft.Check = !files.isEmpty || !pictures.isEmpty ? .everything
            : .beats(SceneEdit.dataOutsideBeatsChanged(present, scene) ? Set(scene.beats.map(\.id)) : SceneEdit.changedBeats(present, scene))
        guard files.isEmpty == false || !pictures.isEmpty || scene != present else {
            throw HarnessError.invalid("The edit changes nothing.")
        }
        return SceneDraft(base: present.asset, files: files, pictures: pictures, fonts: [], scene: scene, check: check)
    }

    private static func newID(_ project: Project) -> String {
        let taken = Set(project.scenes.map(\.id))
        return (1...).lazy.map { "scene-\($0)" }.first { !taken.contains($0) }!
    }

    /// `read_scene`: the page's files (text up to 64 KB in all, the rest by file and offset), its data and beats, and the
    /// pictures the clip may use.
    private static func read(_ fields: [String: JSONValue], project: Project, host: HarnessSceneHost) async throws -> JSONValue {
        let clip = try clip(fields, in: project)
        let pictures = try await host.pictures(project, clip.id).map { choice in
            JSONValue.object(["id": .string(choice.id), "kind": .string(choice.kind.rawValue),
                              "width": .number(Double(choice.width)), "height": .number(Double(choice.height))])
        }
        guard let scene = ProjectScenes.scene(of: clip.id, in: project) else {
            return .object(["clipId": .string(clip.id), "scene": .null, "pictures": .array(pictures)])
        }
        let stored = try host.files(scene.asset)
        if case .string(let name)? = fields["file"] {
            guard let bytes = stored[name] else { throw HarnessError.invalid("file: no such text file in the page; read without file lists them.") }
            let offset = fields["offset"]?.aiInt ?? 0
            guard offset <= bytes.count else { throw HarnessError.invalid("offset: \(name) has \(bytes.count) bytes.") }
            var end = min(bytes.count, offset + partBytes)
            // A part ends where a character does.
            while end < bytes.count, end > offset, bytes[bytes.startIndex + end] & 0xC0 == 0x80 { end -= 1 }
            guard offset == bytes.count || bytes[bytes.startIndex + offset] & 0xC0 != 0x80 else {
                throw HarnessError.invalid("offset: give an offset where a character starts, as nextOffset does.")
            }
            return .object(["clipId": .string(clip.id), "file": .string(name), "offset": .number(Double(offset)),
                            "text": .string(String(decoding: bytes[(bytes.startIndex + offset)..<(bytes.startIndex + end)], as: UTF8.self)),
                            "nextOffset": end < bytes.count ? .number(Double(end)) : .null])
        }
        var budget = partBytes
        let files: [JSONValue] = stored.keys.sorted().map { name in
            let bytes = stored[name]!
            var entry: [String: JSONValue] = ["name": .string(name), "bytes": .number(Double(bytes.count))]
            if bytes.count <= budget { entry["text"] = .string(String(decoding: bytes, as: UTF8.self)); budget -= bytes.count }
            else { entry["more"] = .string("Read it with file \(name).") }
            return .object(entry)
        }
        let beats: [JSONValue] = scene.beats.map { beat in
            .object(["id": .string(beat.id), "name": .string(beat.name), "firstWordId": .string(beat.firstWordId),
                     "lastWordId": .string(beat.lastWordId), "startOffset": .number(beat.startOffset), "endOffset": .number(beat.endOffset)])
        }
        return .object(["clipId": .string(clip.id),
                        "scene": .object(["id": .string(scene.id), "title": .string(scene.title), "enabled": .bool(scene.enabled),
                                          "layers": .array(scene.layers.map { .string($0.rawValue) }),
                                          SceneToolArguments.Key.captions.rawValue: .string(scene.captions.rawValue),
                                          "beats": .array(beats), "data": .object(scene.variants), "files": .array(files)]),
                        "pictures": .array(pictures)])
    }
}
