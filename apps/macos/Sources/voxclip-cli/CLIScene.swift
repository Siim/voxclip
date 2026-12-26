import ArgumentParser
import Foundation
import Synchronization
import VoxClipCore
import VoxClipMedia
import VoxClipSceneClient

/// `voxclip-cli scene add|check|remove` (scene plan 4b, step 6; doc/spec/scenes.md section 18): a clip's graphics from a
/// page folder and the words its beats follow, until the chat (package 5) and the screens (package 7) can. An export
/// through the command line draws the scene as the app's does.
struct SceneCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "scene", abstract: "Add, check or remove a clip's graphics (a scene page).",
                                                    subcommands: [SceneAdd.self, SceneCheck.self, SceneRemove.self])
}

/// What a scene needs besides its page: the beats' words and the data for each shape.
struct SceneAnchors: Decodable {
    struct Beat: Decodable {
        let id: String
        let name: String?
        let firstWordId: String
        let lastWordId: String
        let startOffset: Double?
        let endOffset: Double?
    }
    let title: String?
    /// Some of under, behind and front, in that order.
    let layers: [String]
    /// shown (the default) or hidden, when the page draws the words itself.
    let captions: String?
    let beats: [Beat]
    /// Each shape's data, a JSON file in the folder; by default the folder's scene.json for 9:16.
    let variants: [String: String]?

    /// The file's keys; the help names them from here.
    enum CodingKeys: String, CodingKey { case title, layers, captions, beats, variants }
}

struct SceneAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add", abstract: "Give a clip graphics from a page folder.",
        discussion: """
        The folder holds index.html and its files; it is stored in VoxClip's data by its digest, and this Mac allows it. \
        anchors.json: {"title": "…", "layers": ["behind", "front"], "\(SceneAnchors.CodingKeys.captions.rawValue)": "shown" or "hidden", \
        "beats": [{"id": "…", "name": "…", "firstWordId": "w3", "lastWordId": "w5", "startOffset": 0, "endOffset": 0}], \
        "variants": {"9:16": "scene.json", "16:9": "scene-16x9.json"}}. A variant is that file's data; VoxClip writes each \
        beat's start and end into it from its words when it draws.
        """)
    @Option(help: "The project file.") var project: String
    @Option(help: "The clip: its number in the project's clip list (1 is the first) or its ID.") var clip: String
    @Option(help: "The page folder (index.html, its files, scene.json).") var folder: String
    @Option(help: "The beats' words and the data for each shape (see above).") var anchors: String
    @Flag(help: "Replace the clip's graphics when it has some.") var replace = false
    @Flag(help: "Print one final JSON object on stdout.") var json = false

    mutating func run() async throws {
        let options = self
        try await CLIExecution.run(command: "scene add", json: json) {
            let (value, line) = try await CLIScene.add(options)
            if !options.json { print(line) }
            return value
        }
    }
}

struct SceneCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "check", abstract: "Check a clip's graphics: the folder, this Mac's OK, the beats and the page itself.",
        discussion: "Exit 0 when the graphics can be drawn and the page passes the checker for what it checked, 8 otherwise.")
    @Option(help: "The project file.") var project: String
    @Option(help: "The clip: its number in the project's clip list (1 is the first) or its ID.") var clip: String
    @Option(help: "9:16 (the default), 16:9, 1:1 or 4:5.") var aspect = ClipShape.portrait.rawValue
    @Flag(help: "Skip opening the page in the checker.") var noPage = false
    @Flag(help: "Print one final JSON object on stdout.") var json = false

    mutating func validate() throws {
        guard ClipShape(rawValue: aspect) != nil else { throw ValidationError("--aspect must be 16:9, 9:16, 1:1 or 4:5") }
    }

    mutating func run() async throws {
        let options = self
        let passed = Mutex(true)
        try await CLIExecution.run(command: "scene check", json: json) {
            let (value, lines, ok) = try await CLIScene.check(options)
            passed.withLock { $0 = ok }
            if !options.json { print(lines.joined(separator: "\n")) }
            return value
        }
        if !passed.withLock({ $0 }) { throw ExitCode(Check.warningExitCode) }
    }
}

struct SceneRemove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: "Take a clip's graphics away.")
    @Option(help: "The project file.") var project: String
    @Option(help: "The clip: its number in the project's clip list (1 is the first) or its ID.") var clip: String
    @Flag(help: "Print one final JSON object on stdout.") var json = false

    mutating func run() async throws {
        let options = self
        try await CLIExecution.run(command: "scene remove", json: json) {
            let url = URL(fileURLWithPath: options.project).standardizedFileURL
            let original = try? Data(contentsOf: url)
            var project = try await JSONProjectStore().load(from: url)
            let clip = try CLIScene.clip(options.clip, in: project)
            project = try CLIScene.applying(.remove(clipId: clip.id), to: project)
            try await CLIScene.save(project, to: url, loaded: original)
            if !options.json { print("Removed the graphics of clip \(clip.id).") }
            return CLIWorkflow.success("scene remove", fields: ["clipId": .string(clip.id)])
        }
    }
}

enum CLIScene {
    static func clip(_ name: String, in project: Project) throws -> ClipRange {
        let clips = project.edits.clips
        // The bounds first: nothing is taken from a number that may be Int.min.
        if let number = Int(name), number >= 1, number <= clips.count { return clips[number - 1] }
        if let named = clips.first(where: { $0.id == name }) { return named }
        throw ValidationError("The requested clip does not exist.")
    }

    static func applying(_ edit: SceneEdit, to project: Project) throws -> Project {
        do { return try ProjectScenes.apply(edit, to: project).project }
        catch let refusal as SceneEditRefusal { throw ValidationError(refusal.copy) }
    }

    static let changedMeanwhile = "The project file changed meanwhile. Nothing was saved; run the command again."

    /// Saves `project` over `url` only while the file still holds the bytes it was loaded from, as the harness saves a page
    /// (`HarnessProject.scene`, review 5, cause 8): a project saved elsewhere meanwhile is never overwritten.
    static func save(_ project: Project, to url: URL, loaded original: Data?) async throws {
        guard let original, (try? Data(contentsOf: url)) == original else { throw ValidationError(changedMeanwhile) }
        try await JSONProjectStore().save(project, to: url)
    }

    static func assets() -> SceneAssets { SceneAssets(root: DataLocations().root.appendingPathComponent("Scenes", isDirectory: true)) }

    /// A variant's data: the file's object with the beats' `start` and `end` left out (VoxClip writes them).
    static func variant(_ url: URL) throws -> JSONValue {
        guard case .object(var data) = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)) else {
            throw ValidationError("\(url.lastPathComponent) must hold one JSON object.")
        }
        if case .array(let beats) = data["beats"] {
            data["beats"] = .array(beats.map { beat in
                guard case .object(var fields) = beat else { return beat }
                fields.removeValue(forKey: "start"); fields.removeValue(forKey: "end")
                return .object(fields)
            })
        }
        return .object(data)
    }

    static func add(_ options: SceneAdd) async throws -> (JSONValue, String) {
        let url = URL(fileURLWithPath: options.project).standardizedFileURL
        let original = try? Data(contentsOf: url)
        var project = try await JSONProjectStore().load(from: url)
        let clip = try clip(options.clip, in: project)
        let folder = URL(fileURLWithPath: options.folder, isDirectory: true).standardizedFileURL
        let anchors: SceneAnchors
        do { anchors = try JSONDecoder().decode(SceneAnchors.self, from: Data(contentsOf: URL(fileURLWithPath: options.anchors))) }
        catch { throw ValidationError("anchors.json can't be read: \(error.localizedDescription)") }
        let layers = try anchors.layers.map { name -> ProjectScene.Layer in
            guard let layer = ProjectScene.Layer(rawValue: name) else { throw ValidationError("Layers are under, behind and front; not \(name).") }
            return layer
        }
        let captions = try anchors.captions.map { name -> ProjectScene.Captions in
            guard let value = ProjectScene.Captions(rawValue: name) else { throw ValidationError("\(SceneAnchors.CodingKeys.captions.rawValue) is shown or hidden.") }
            return value
        } ?? .shown
        var variants: [String: JSONValue] = [:]
        for (shape, file) in anchors.variants ?? [ClipShape.portrait.rawValue: "scene.json"] {
            guard ClipShape(rawValue: shape) != nil else { throw ValidationError("Variants are for 9:16, 16:9, 1:1 and 4:5; not \(shape).") }
            guard !file.contains("/"), !file.hasPrefix(".") else { throw ValidationError("A variant is a file in the folder: \(file).") }
            variants[shape] = try variant(folder.appendingPathComponent(file))
        }
        let beats = anchors.beats.map { beat in
            ProjectScene.Beat(id: beat.id, name: beat.name ?? beat.id, firstWordId: beat.firstWordId, lastWordId: beat.lastWordId,
                              startOffset: beat.startOffset ?? 0, endOffset: beat.endOffset ?? 0)
        }
        let existing = ProjectScenes.scene(of: clip.id, in: project)
        if existing != nil, !options.replace { throw ValidationError("This clip has graphics already. Add --replace to replace them.") }
        let scene = ProjectScene(id: existing?.id ?? String("scene-\(clip.id)".prefix(64)), clipId: clip.id,
                                 title: anchors.title ?? folder.lastPathComponent, asset: "", layers: layers, captions: captions,
                                 beats: beats, variants: variants)
        // The one way a page becomes a clip's graphics, as in the chat (lead, step 4b): the scene on the project, the checker
        // on every shape, then the folder stored by its digest and allowed. A refused add stores, allows and saves nothing.
        let helper: URL
        do { helper = try SceneHelper.locate() } catch let error as SceneError { throw ValidationError(error.description) }
        let digest: String, report: String
        switch try await SceneToolHost.admit(folder, scene: scene, project: project, assets: assets(), helper: helper) {
        case .refused(let words): throw ValidationError(words)
        case .admitted(let made, let lines, let placed): digest = made; report = lines; project = placed
        }
        try await save(project, to: url, loaded: original)
        let shapes = scene.shapes.map(\.rawValue)
        let line = "\(existing == nil ? "Added" : "Replaced") the graphics of clip \(clip.id): \(beats.count) beat\(beats.count == 1 ? "" : "s"), "
            + "made for \(shapes.joined(separator: " and ")), page \(digest.prefix(12))."
        return (CLIWorkflow.success("scene add", fields: ["clipId": .string(clip.id), "sceneId": .string(scene.id), "asset": .string(digest),
                                                         "shapes": .array(shapes.map(JSONValue.string)), "check": .string(report)]), line)
    }

    static func check(_ options: SceneCheck) async throws -> (JSONValue, [String], Bool) {
        let url = URL(fileURLWithPath: options.project).standardizedFileURL
        let project = try await JSONProjectStore().load(from: url)
        let clip = try clip(options.clip, in: project)
        guard let scene = ProjectScenes.scene(of: clip.id, in: project) else { throw ValidationError("This clip has no graphics.") }
        let shape = ClipShape(rawValue: options.aspect) ?? .portrait
        var lines: [String] = ["Graphics of clip \(clip.id): \(scene.title)\(scene.enabled ? "" : " (switched off)")."]
        var problems: [String] = []
        let assets = assets()
        if !assets.isAllowed(scene.asset) { problems.append(SceneFrames.needsOK) }
        do { _ = try assets.check(scene.asset) } catch let problem as SceneAssetProblem { problems.append(problem.description) }
        let helper: URL?
        do { helper = try SceneHelper.locate() } catch let error as SceneError { helper = nil; problems.append(error.description) }
        // The render a 30 fps export of this shape makes: the beats' times and the groups it draws.
        let request = RenderRequest(sourceURL: URL(fileURLWithPath: project.media.source.absolutePath),
                                    plan: try RenderCallerInputs.editPlan(project: project, clipID: clip.id),
                                    output: OutputSpec(size: shape.size, fps: 30, videoBitrate: 1))
        let render = try RenderCallerInputs.prepare(request, project: project, clipID: clip.id, dataRoot: DataLocations().root.resolvingSymlinksInPath())
        var groups: [JSONValue] = []
        var report: [JSONValue] = []
        if let input = render.scene {
            if let problem = input.problem { problems.append(problem) }
            let playing = Set(input.beats.map(\.id))
            for beat in input.beats { lines.append(String(format: "  %@: %.2f to %.2f s", beat.id, beat.start, beat.end)) }
            for beat in scene.beats where !playing.contains(beat.id) { lines.append("  \(beat.id): not shown, its words are cut.") }
            for group in input.groups { groups.append(.object(["frames": .array([.number(Double(group.frames.lowerBound)), .number(Double(group.frames.upperBound))])])) }
            if !options.noPage, let helper, problems.isEmpty {
                let identity = try SceneHelperIdentity.of(helper)
                for (index, group) in input.groups.enumerated() {
                    let key = SceneFrameKey(asset: input.asset, data: group.data, width: input.width, height: input.height, fps: input.fps,
                                            frameCount: group.frames.count, layers: input.layers.map(SceneFrames.layer), helper: identity)
                    let job = SceneDrawJob(key: key, folder: input.folder, frames: [0..<group.frames.count])
                    let result = await SceneChecker.check(job.spec, helper: helper)
                    lines.append("Group \(index + 1) (frames \(group.frames.lowerBound) to \(group.frames.upperBound - 1)):")
                    lines.append(contentsOf: result.text.split(separator: "\n").map { "  " + $0 })
                    if !result.passed { problems.append("Group \(index + 1) does not pass the checker.") }
                    report.append(.object(["group": .number(Double(index + 1)), "passed": .bool(result.passed), "text": .string(result.text)]))
                }
            }
        } else if !render.sceneMadeFor.isEmpty {
            problems.append("These graphics were made for \(render.sceneMadeFor.map(\.rawValue).joined(separator: " and ")), not \(shape.rawValue).")
        } else {
            lines.append("  No beat is shown: every beat's words are cut, or the graphics are switched off.")
        }
        lines.append(contentsOf: problems.map { "Problem: " + $0 })
        lines.append(problems.isEmpty ? "The graphics can be drawn." : "The graphics can't be drawn as they are.")
        let value = CLIWorkflow.success("scene check", fields: ["clipId": .string(clip.id), "drawable": .bool(problems.isEmpty),
            "problems": .array(problems.map(JSONValue.string)), "groups": .array(groups), "checker": .array(report)])
        return (value, lines, problems.isEmpty)
    }
}
