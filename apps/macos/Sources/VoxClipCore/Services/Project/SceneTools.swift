import Foundation
import Synchronization

/// The one switch for the chat's scene and music tools (scene plan package 5). Off in every build: while it is off the
/// tools are in no list, prompt or schema the model sees, and the prompt is byte for byte as before. A chat session reads
/// it once, when it is made.
public enum AgentScenes {
    public static var enabled: Bool { override ?? false }

    /// Only tests and `voxclip-cli … --scenes` turn the switch on.
    @TaskLocal package static var override: Bool?

    /// A directing run on a connector that bills by the token (an API key) can cost real money, and nothing asks the
    /// creator yet: until package 7 shows the price and asks, the tools aren't listed there. This one line turns them on
    /// (`false`); tests try what it turns on through `tokenBilledOverride`.
    package static var onTokenBilledConnectors: Bool { tokenBilledOverride ?? false }
    @TaskLocal package static var tokenBilledOverride: Bool?

    /// The sign-in a connector found as it sent a request with the scene tools isn't a plan, and the tools aren't on for
    /// keys (review 5, cause 7): the request doesn't go out, and the session builds it again, after the connector's check,
    /// without them. An OK for ordinary chat on a key doesn't cover a directing run.
    struct NeedsPlan: Error {}

    /// A directing run (one that asked for the guide, decision 6): its steps, its minutes (the time the app spends checking
    /// pages doesn't count, lead step 4), its reply size a step, and its looks at one clip's finished picture.
    package static let directingSteps = 40
    package static let directingSeconds: Double = 45 * 60
    package static let directingOutputTokens = 16_384
    package static let directingLooks = 8
    package static let outOfSteps = "Finish now: this request used its 40 steps."
    package static let outOfTime = "Finish now: this request used its 45 minutes."
    package static let outOfLooks = "Finish now: this request already looked at this clip's finished picture eight times."

    /// What a scene or music tool answers on such a connector.
    package static let notListedRefusal = "Graphics need Claude Code or Codex for now."
}

/// Where a directing run is, for the screens of package 7: writing its first page, a page being checked, a look at the
/// finished picture (the clip's look `number` of `of`), or correcting after a report or a look. A run that ends is done.
public enum AgentScenePhase: Equatable, Sendable {
    case writing
    case checking
    case looking(number: Int, of: Int)
    case correcting
}

/// The time a directing run may take (scene plan package 5, step 4): 45 minutes, and the time the app spends checking its
/// pages doesn't count. Copies of a run share it; a harness run's CLI process reads it while it waits.
public final class AgentRunClock: Sendable {
    private struct State {
        var directing = false
        var checked: Double = 0
        var active = 0
        var since: Date?
    }
    private let state = Mutex(State())

    public init() {}

    func direct() { state.withLock { $0.directing = true } }
    var directing: Bool { state.withLock { $0.directing } }

    func beginCheck(at time: Date) {
        state.withLock { s in
            if s.active == 0 { s.since = time }
            s.active += 1
        }
    }

    func endCheck(at time: Date) {
        state.withLock { s in
            guard s.active > 0 else { return }
            s.active -= 1
            if s.active == 0, let since = s.since { s.checked += max(0, time.timeIntervalSince(since)); s.since = nil }
        }
    }

    /// The seconds spent checking pages, a check under way included.
    func checkedSeconds(at time: Date) -> Double {
        state.withLock { s in s.checked + (s.since.map { max(0, time.timeIntervalSince($0)) } ?? 0) }
    }

    /// Whether a directing run that started at `start` has used its 45 minutes at `time`.
    func outOfTime(started start: Date, at time: Date) -> Bool {
        directing && time.timeIntervalSince(start) - checkedSeconds(at: time) >= AgentScenes.directingSeconds
    }

    /// What a request whose own limit is `base` may run beyond it at `time`: the time spent checking, and once the run
    /// directs, its 45 minutes and two more for the answer.
    func extra(over base: Duration, at time: Date) -> Duration {
        let seconds = checkedSeconds(at: time) + (directing ? max(0, AgentScenes.directingSeconds + 120 - Double(base.components.seconds)) : 0)
        return .seconds(seconds)
    }
}

/// The chat's scene and music tools, listed after the harness tools while `AgentScenes` is on.
public enum SceneTool: String, CaseIterable, Sendable {
    case sceneGuide = "scene_guide"
    case writeScene = "write_scene"
    case editScene = "edit_scene"
    case readScene = "read_scene"
    case musicFacts = "music_facts"
    case placeMusicMoment = "place_music_moment"

    /// The tools exactly as the model reads them (`shared/schemas/scene-tools.schema.json`), in `allCases` order.
    package static func definitions(shared: SharedResources) throws -> [JSONValue] {
        let data = try Data(contentsOf: shared.root.appendingPathComponent("schemas/scene-tools.schema.json"))
        let tools = try JSONDecoder().decode(JSONValue.self, from: data)[ai: "tools"].aiArray
        guard tools.compactMap({ $0[ai: "name"].aiString }) == allCases.map(\.rawValue) else {
            throw HarnessError.invalid("The scene tool schema is missing or invalid.")
        }
        return tools
    }
}

/// The page contract and the director's rules, which `scene_guide` returns (`shared/prompts/scene-guide.md`). Its contract
/// is sections 1 to 10 of doc/spec/scenes.md, word for word; a test keeps them equal.
public enum SceneGuide {
    package static func text(shared: SharedResources) throws -> String {
        let url = shared.root.appendingPathComponent("prompts/scene-guide.md")
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { throw VoxClipError.sharedResourcesMissing }
        return text
    }
}

public enum SceneTools {
    /// What the tools that later steps of package 5 bring answer until then.
    /// The most a scene call may weigh on the way in, while the switch is on: the tools' 1 MB of text and data, with room
    /// for JSON's escapes. With the switch off the harness keeps its 128 KB.
    package static let maximumRequestBytes = 2 * 1_024 * 1_024
    /// What a call over that hears, in the endpoint's and the command line's words alike.
    package static let tooLarge = "The call is over 1 MB: send the page in smaller steps."

    /// `scene_guide`: the guide as data.
    package static func guide(arguments: JSONValue, shared: SharedResources) throws -> JSONValue {
        try SceneToolArguments.check(.sceneGuide, arguments)
        return .object(["guide": .string(try SceneGuide.text(shared: shared))])
    }
}

/// The tools' argument rules, checked before anything else and the same on Windows
/// (`shared/fixtures/agent-chat/scene-tool-cases.json`). Rules that need the project (an unknown clip, word or picture, a
/// font that isn't bundled) come after these, on the Mac.
public enum SceneToolArguments {
    /// The JSON keys, each written once.
    enum Key: String {
        case clipId, title, files, pictures, fonts, layers, captions, beats, data, replace, set, file, offset, trackId, wordId
        case trackSeconds, cuts, name, text, id, family, weight, find, with, shape, pointer, value, firstWordId, lastWordId
        case startOffset, endOffset, start, end
    }

    /// In the order the messages name them.
    package static let shapes = [ClipShape.portrait, .landscape, .portraitFourFive, .square].map(\.rawValue)
    package static let textExtensions: Set<String> = ["html", "css", "js", "svg", "json", "txt"]
    package static let fontExtensions: Set<String> = ["ttf", "otf", "woff", "woff2"]
    /// 400 KB of text a file, 1 MB a call (scene plan package 5, decision 2).
    package static let maximumFileBytes = 409_600
    package static let maximumCallSize = 1_048_576
    static let fileNameRule = "use letters, digits, . _ - and / between parts; no part may be empty or start with a dot, at most 8 parts."
    static let textOnly = "text files only: .html .css .js .svg .json .txt."
    static let id = #"\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z"#

    package static func check(_ tool: SceneTool, _ arguments: JSONValue) throws {
        var size = 0
        switch tool {
        case .sceneGuide:
            _ = try HarnessTimeline.requireObject(arguments, keys: [])
        case .writeScene:
            let fields = try object(arguments, [.clipId, .title, .files, .pictures, .fonts, .layers, .captions, .beats, .data])
            try clip(fields)
            if let title = fields[Key.title.rawValue] { try line(title, "title") }
            var names = FolderNames()
            let files = try list(fields[Key.files.rawValue], 1...64, "files", "one to 64 files, index.html among them.")
            for (index, file) in files.enumerated() {
                let at = "files/\(index)"
                let entry = try entry(file, [.name, .text], at, "a name and its text.")
                guard case .string(let name) = entry[Key.name.rawValue], case .string(let text) = entry[Key.text.rawValue] else {
                    throw fail(at, "a name and its text.")
                }
                try fileName(name, "\(at)/name", extensions: textExtensions, wrongType: textOnly)
                if name.lowercased() == "scene.json" { throw fail("\(at)/name", "scene.json comes from data.") }
                try names.add(name, "\(at)/name")
                guard text.utf8.count <= maximumFileBytes else { throw fail("\(at)/text", "over 400 KB.") }
                size += text.utf8.count
            }
            guard files.contains(where: { $0[ai: Key.name.rawValue] == .string("index.html") }) else { throw fail("files", "index.html is missing.") }
            try pictures(fields[Key.pictures.rawValue], names: &names)
            if let fonts = fields[Key.fonts.rawValue] {
                for (index, font) in try list(fonts, 0...8, "fonts", "at most 8, each a family, a weight and a name.").enumerated() {
                    let at = "fonts/\(index)"
                    let entry = try entry(font, [.family, .weight, .name], at, "a family, a weight and a name.")
                    guard case .string(let family) = entry[Key.family.rawValue],
                          family.range(of: #"\A[A-Za-z0-9][A-Za-z0-9 ]{0,99}\z"#, options: .regularExpression) != nil else {
                        throw fail("\(at)/family", "a bundled family, as propose_timeline lists them.")
                    }
                    guard case .number(let weight) = entry[Key.weight.rawValue], weight.rounded() == weight, (100...1000).contains(weight) else {
                        throw fail("\(at)/weight", "a whole number from 100 to 1000.")
                    }
                    guard case .string(let name) = entry[Key.name.rawValue] else { throw fail("\(at)/name", fileNameRule) }
                    try fileName(name, "\(at)/name", extensions: fontExtensions, wrongType: ".ttf, .otf, .woff or .woff2, as the bundled file.")
                    try names.add(name, "\(at)/name")
                }
            }
            let order = ProjectScene.Layer.allCases.map(\.rawValue)
            let layers = try list(fields[Key.layers.rawValue], 1...3, "layers", "some of under, behind, front, in that order.").map { value -> Int in
                guard case .string(let layer) = value, let place = order.firstIndex(of: layer) else {
                    throw fail("layers", "some of under, behind, front, in that order.")
                }
                return place
            }
            guard zip(layers, layers.dropFirst()).allSatisfy({ $0 < $1 }) else { throw fail("layers", "some of under, behind, front, in that order.") }
            try captions(fields[Key.captions.rawValue])
            let ids = try beats(fields[Key.beats.rawValue])
            let data = try object(fields[Key.data.rawValue], "data", "scene.json for some of 9:16, 16:9, 4:5 and 1:1.")
            guard !data.isEmpty, Set(data.keys).isSubset(of: shapes) else { throw fail("data", "scene.json for some of 9:16, 16:9, 4:5 and 1:1.") }
            for shape in shapes {
                guard let variant = data[shape] else { continue }
                size += try self.variant(variant, "data/\(shape)", beats: ids)
            }
        case .editScene:
            let fields = try object(arguments, [.clipId, .replace, .set, .beats, .pictures, .captions])
            try clip(fields)
            guard fields.count > 1 else { throw HarnessError.invalid("Say what to change: replace, set, beats, pictures or captions.") }
            if let replace = fields[Key.replace.rawValue] {
                for (index, item) in try list(replace, 1...32, "replace", "one to 32 replacements.").enumerated() {
                    let at = "replace/\(index)"
                    let entry = try entry(item, [.file, .find, .with], at, "a file, the text to find and the text to put in its place.")
                    guard case .string(let file) = entry[Key.file.rawValue], case .string(let find) = entry[Key.find.rawValue],
                          case .string(let with) = entry[Key.with.rawValue] else {
                        throw fail(at, "a file, the text to find and the text to put in its place.")
                    }
                    try fileName(file, "\(at)/file", extensions: textExtensions, wrongType: textOnly)
                    if file.lowercased() == "scene.json" { throw fail("\(at)/file", "scene.json comes from data; change it with set.") }
                    guard !find.isEmpty else { throw fail("\(at)/find", "the exact text to change, found once in the file.") }
                    guard find.utf8.count <= maximumFileBytes else { throw fail("\(at)/find", "over 400 KB.") }
                    guard with.utf8.count <= maximumFileBytes else { throw fail("\(at)/with", "over 400 KB.") }
                    size += find.utf8.count + with.utf8.count
                }
            }
            if let set = fields[Key.set.rawValue] {
                for (index, item) in try list(set, 1...64, "set", "one to 64 values.").enumerated() {
                    let at = "set/\(index)"
                    guard case .object(let entry) = item, Set(entry.keys) == [Key.shape.rawValue, Key.pointer.rawValue, Key.value.rawValue],
                          let value = entry[Key.value.rawValue] else { throw fail(at, "a shape, a pointer and a value.") }
                    guard case .string(let shape) = entry[Key.shape.rawValue], shapes.contains(shape) else { throw fail("\(at)/shape", "9:16, 16:9, 4:5 or 1:1.") }
                    guard case .string(let pointer) = entry[Key.pointer.rawValue], let parts = Self.pointer(pointer) else {
                        throw fail("\(at)/pointer", "a JSON pointer into the data, such as /beats/0/text.")
                    }
                    if parts.count == 3, parts[0] == Key.beats.rawValue, [Key.start.rawValue, Key.end.rawValue].contains(parts[2]) {
                        throw fail("\(at)/pointer", "VoxClip writes start and end from the words; change the beat's words or offsets.")
                    }
                    size += ProjectScenes.weight(value)
                }
            }
            if let beats = fields[Key.beats.rawValue] { _ = try self.beats(beats) }
            var names = FolderNames()
            try pictures(fields[Key.pictures.rawValue], names: &names)
            if let captions = fields[Key.captions.rawValue] { try self.captions(captions) }
        case .readScene:
            let fields = try object(arguments, [.clipId, .file, .offset])
            try clip(fields)
            if let file = fields[Key.file.rawValue] {
                guard case .string(let name) = file else { throw fail("file", fileNameRule) }
                try fileName(name, "file", extensions: nil, wrongType: fileNameRule)
            }
            if let offset = fields[Key.offset.rawValue] {
                guard fields[Key.file.rawValue] != nil else { throw fail("offset", "only with file.") }
                guard case .number(let byte) = offset, byte.rounded() == byte, byte >= 0, byte < 1e15 else { throw fail("offset", "a whole number from 0.") }
            }
        case .musicFacts:
            let fields = try object(arguments, [.clipId, .trackId])
            try clip(fields)
            try track(fields)
        case .placeMusicMoment:
            let fields = try object(arguments, [.clipId, .wordId, .trackSeconds, .trackId, .cuts])
            try clip(fields)
            try word(fields[Key.wordId.rawValue], "wordId")
            guard case .number(let seconds)? = fields[Key.trackSeconds.rawValue], seconds.isFinite, seconds >= 0 else {
                throw fail("trackSeconds", "seconds into the track, 0 or more.")
            }
            try track(fields)
            if let cuts = fields[Key.cuts.rawValue], cuts != .string("bars"), cuts != .string("quietSpots") { throw fail("cuts", "bars or quietSpots.") }
        }
        guard size <= maximumCallSize else { throw HarnessError.invalid(SceneTools.tooLarge) }
    }

    /// A scene's data on every shape it has, by the rule write_scene checks: for the data an edit leaves.
    package static func checkData(_ variants: [String: JSONValue], beats ids: [String]) throws {
        for shape in shapes { if let data = variants[shape] { _ = try variant(data, "data/\(shape)", beats: ids) } }
    }

    /// The parts of an RFC 6901 pointer below the root, or nil when it isn't one.
    package static func pointer(_ text: String) -> [String]? {
        guard text.hasPrefix("/"), text.utf8.count <= 512 else { return nil }
        var parts: [String] = []
        for raw in text.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            var part = "", escape = false
            for character in raw {
                if escape {
                    guard character == "0" || character == "1" else { return nil }
                    part.append(character == "0" ? "~" : "/")
                    escape = false
                } else if character == "~" { escape = true } else { part.append(character) }
            }
            guard !escape else { return nil }
            parts.append(part)
        }
        return parts
    }

    private static func fail(_ path: String, _ reason: String) -> HarnessError { .invalid("\(path): \(reason)") }

    private static func object(_ arguments: JSONValue, _ keys: [Key]) throws -> [String: JSONValue] {
        try HarnessTimeline.requireObject(arguments, keys: Set(keys.map(\.rawValue)))
    }

    private static func object(_ value: JSONValue?, _ path: String, _ reason: String) throws -> [String: JSONValue] {
        guard case .object(let fields)? = value else { throw fail(path, reason) }
        return fields
    }

    /// An object with only `keys`, none of them null; the required ones are checked by the caller.
    private static func entry(_ value: JSONValue, _ keys: [Key], _ path: String, _ reason: String) throws -> [String: JSONValue] {
        guard case .object(let fields) = value, Set(fields.keys).isSubset(of: keys.map(\.rawValue)), !fields.values.contains(.null) else {
            throw fail(path, reason)
        }
        return fields
    }

    private static func list(_ value: JSONValue?, _ count: ClosedRange<Int>, _ path: String, _ reason: String) throws -> [JSONValue] {
        guard case .array(let items)? = value, count.contains(items.count) else { throw fail(path, reason) }
        return items
    }

    private static func clip(_ fields: [String: JSONValue]) throws {
        guard case .string(let clip)? = fields[Key.clipId.rawValue], clip.range(of: id, options: .regularExpression) != nil else {
            throw fail("clipId", "name the clip by its id from read_clips.")
        }
    }

    private static func track(_ fields: [String: JSONValue]) throws {
        guard let track = fields[Key.trackId.rawValue] else { return }
        guard case .string(let text) = track, text.range(of: id, options: .regularExpression) != nil else {
            throw fail("trackId", "a track id from find_music, or none for the clip's own music.")
        }
    }

    private static func word(_ value: JSONValue?, _ path: String) throws {
        guard case .string(let word)? = value, !word.isEmpty, word.unicodeScalars.count <= 128 else { throw fail(path, "a word id from read_transcript.") }
    }

    private static func line(_ value: JSONValue, _ path: String) throws {
        do { _ = try HarnessChatTools.text(value, max: ProjectScenes.maximumTitle) } catch { throw fail(path, "one line of at most 200 characters.") }
    }

    private static func captions(_ value: JSONValue?) throws {
        guard case .string(let text)? = value, ProjectScene.Captions(rawValue: text) != nil else { throw fail(Key.captions.rawValue, "shown or hidden.") }
    }

    /// A file name in the folder: ASCII letters, digits, `.`, `_`, `-`, parts split by `/`, none empty or starting with a
    /// dot, at most 8 parts, and the last part's extension in `extensions` (any when nil).
    private static func fileName(_ name: String, _ path: String, extensions: Set<String>?, wrongType: String) throws {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard name.utf8.count <= 255, name.range(of: #"\A[A-Za-z0-9._/-]+\z"#, options: .regularExpression) != nil, parts.count <= 8,
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { throw fail(path, fileNameRule) }
        guard let extensions else { return }
        let last = parts[parts.count - 1]
        guard let dot = last.lastIndex(of: "."), extensions.contains(String(last[last.index(after: dot)...])) else { throw fail(path, wrongType) }
    }

    private static func pictures(_ value: JSONValue?, names: inout FolderNames) throws {
        guard let value else { return }
        for (index, picture) in try list(value, 0...32, "pictures", "at most 32, each an id and a name.").enumerated() {
            let at = "pictures/\(index)"
            let entry = try entry(picture, [.id, .name], at, "an id and a name.")
            guard case .string(let picture) = entry[Key.id.rawValue], picture.range(of: id, options: .regularExpression) != nil else {
                throw fail("\(at)/id", "a picture id from read_scene.")
            }
            guard case .string(let name) = entry[Key.name.rawValue] else { throw fail("\(at)/name", fileNameRule) }
            try fileName(name, "\(at)/name", extensions: ["png"], wrongType: "name pictures .png; VoxClip copies each as a PNG.")
            try names.add(name, "\(at)/name")
        }
    }

    /// The beats' ids, in order.
    private static func beats(_ value: JSONValue?) throws -> [String] {
        var ids: [String] = []
        for (index, beat) in try list(value, 1...ProjectScenes.maximumBeats, "beats", "one to 64.").enumerated() {
            let at = "beats/\(index)"
            let entry = try entry(beat, [.id, .name, .firstWordId, .lastWordId, .startOffset, .endOffset], at,
                                  "an id, a name, firstWordId, lastWordId and offsets.")
            guard [Key.id, .name, .firstWordId, .lastWordId].allSatisfy({ entry[$0.rawValue] != nil }) else {
                throw fail(at, "an id, a name, firstWordId, lastWordId and offsets.")
            }
            guard case .string(let id) = entry[Key.id.rawValue], id.range(of: ProjectScenes.identifier, options: .regularExpression) != nil else {
                throw fail("\(at)/id", "letters, digits and . _ : - only, at most 64, starting with a letter or digit.")
            }
            guard !ids.contains(id) else { throw fail("\(at)/id", "another beat has this id.") }
            ids.append(id)
            try line(entry[Key.name.rawValue]!, "\(at)/name")
            try word(entry[Key.firstWordId.rawValue], "\(at)/firstWordId")
            try word(entry[Key.lastWordId.rawValue], "\(at)/lastWordId")
            for key in [Key.startOffset, .endOffset] {
                guard let offset = entry[key.rawValue] else { continue }
                guard case .number(let seconds) = offset, seconds.isFinite, abs(seconds) <= ProjectScenes.maximumOffset else {
                    throw fail("\(at)/\(key.rawValue)", "seconds from -10 to 10.")
                }
            }
        }
        return ids
    }

    /// One shape's data: an object of at most 256 KB whose beats are the scene's beats, once each, without times. Its weight.
    private static func variant(_ value: JSONValue, _ path: String, beats ids: [String]) throws -> Int {
        guard case .object(let fields) = value else { throw fail(path, "an object, as scene.json.") }
        let weight = ProjectScenes.weight(value)
        guard weight <= ProjectScenes.maximumVariantWeight else { throw fail(path, "over 256 KB a shape.") }
        let every = "every beat once, by the ids in beats."
        guard case .array(let entries)? = fields[Key.beats.rawValue] else { throw fail("\(path)/beats", every) }
        for (index, entry) in entries.enumerated() {
            guard case .object(let beat) = entry, case .string? = beat[Key.id.rawValue] else { throw fail("\(path)/beats", every) }
            if beat[Key.start.rawValue] != nil || beat[Key.end.rawValue] != nil {
                throw fail("\(path)/beats/\(index)", "leave out start and end; VoxClip writes them from the words.")
            }
        }
        // The editor's rule decides (`ProjectScenes.beatsProblem`), so the chat, the command line and the editor keep one
        // rule for a shape's beats; the call says it in its own words, with the path.
        let scene = ProjectScene(id: "call", clipId: "call", title: "", asset: "", layers: [], captions: .shown,
                                 beats: ids.map { .init(id: $0, name: $0, firstWordId: $0, lastWordId: $0) }, variants: [:])
        guard ProjectScenes.beatsProblem(scene, shape: path, data: value) == nil else { throw fail("\(path)/beats", every) }
        return weight
    }

    /// The names in one folder, compared without case as the Mac's disks do: no two files, and no file where another
    /// file's folder is.
    private struct FolderNames {
        var files: Set<String> = []
        var folders: Set<String> = []

        mutating func add(_ name: String, _ path: String) throws {
            let lower = name.lowercased()
            let parts = lower.split(separator: "/")
            let prefixes = (1..<max(1, parts.count)).map { parts.prefix($0).joined(separator: "/") }
            guard !files.contains(lower), !folders.contains(lower), prefixes.allSatisfy({ !files.contains($0) }) else {
                throw SceneToolArguments.fail(path, "another file has this name.")
            }
            files.insert(lower)
            folders.formUnion(prefixes)
        }
    }
}
