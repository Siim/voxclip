import Foundation

/// Graphics a clip owns: a scene page (doc/spec/scenes.md) drawn under, behind and in front of the person. One per clip at
/// most, schema v11 only (editing.md §10.12, ADR-R64). The page's folder lives in the app's data under `asset`; the file
/// holds only what a person can change: the beats' words and the page's data for each shape.
public struct ProjectScene: Codable, Sendable, Equatable {
    /// The page's layers, bottom to top (scenes.md §4).
    public enum Layer: String, Codable, Sendable, CaseIterable, Comparable {
        case under, behind, front
        public static func < (a: Layer, b: Layer) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }
    }

    /// Whether VoxClip's captions show over the scene, or the page draws the words itself.
    public enum Captions: String, Codable, Sendable { case shown, hidden }

    /// One moment of the scene, anchored to the clip's words. VoxClip writes its `start` and `end` into the page's data
    /// from the words' places on the clip's rendered time (`SceneTiming`); the page never sees a word.
    public struct Beat: Codable, Sendable, Equatable {
        /// The beat's id in the page's data (`beats[].id`).
        public var id: String
        public var name: String
        public var firstWordId: String
        public var lastWordId: String
        /// Seconds added to the first word's start (negative: earlier).
        public var startOffset: Double
        /// Seconds added to the last word's end.
        public var endOffset: Double

        public init(id: String, name: String, firstWordId: String, lastWordId: String, startOffset: Double = 0, endOffset: Double = 0) {
            self.id = id; self.name = name; self.firstWordId = firstWordId; self.lastWordId = lastWordId
            self.startOffset = startOffset; self.endOffset = endOffset
        }
    }

    public var id: String
    public var clipId: String
    public var title: String
    public var enabled: Bool
    /// The folder's digest: lowercase SHA-256 over its names and bytes (`SceneAsset`).
    public var asset: String
    /// The layers the page draws, bottom to top.
    public var layers: [Layer]
    public var captions: Captions
    /// In the order of the file; a beat whose words are all cut is left out of the drawing, never out of the file.
    public var beats: [Beat]
    /// The page's data for each shape (`ClipShape` raw value: 9:16, 16:9, 4:5, 1:1), `scene.json` without the times. A
    /// shape without a variant renders without the scene.
    public var variants: [String: JSONValue]

    /// The keys of a scene in the file, in its order: `validateWire` checks them by these names.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, clipId, title, enabled, asset, layers, captions, beats, variants
    }

    public init(id: String, clipId: String, title: String, enabled: Bool = true, asset: String, layers: [Layer],
                captions: Captions = .shown, beats: [Beat], variants: [String: JSONValue]) {
        self.id = id; self.clipId = clipId; self.title = title; self.enabled = enabled; self.asset = asset
        self.layers = layers; self.captions = captions; self.beats = beats; self.variants = variants
    }

    /// The data for `shape`, or nil when the scene was not made for it.
    public func variant(for shape: ClipShape) -> JSONValue? { variants[shape.rawValue] }

    /// The shapes the scene has data for, in `ClipShape` order ("made for 9:16").
    public var shapes: [ClipShape] { ClipShape.allCases.filter { variants[$0.rawValue] != nil } }
}

/// Project-level rules for `scenes` (editing.md §10.12).
public enum ProjectScenes {
    /// A variant's weight (`weight(_:)`) may be at most this: about 256 KB of compact JSON, so Undo stays light.
    public static let maximumVariantWeight = 262_144
    public static let maximumBeats = 64
    public static let maximumOffset = 10.0
    public static let maximumTitle = 200

    static let identifier = #"\A[A-Za-z0-9][A-Za-z0-9._:-]{0,63}\z"#
    static let digest = #"\A[0-9a-f]{64}\z"#

    /// A variant's size measured the same way on every platform: a string is its UTF-8 bytes plus 2, a number 8, true and
    /// null 4, false 5; an array or object 2 plus its items, one comma between items, and for an object each key (as a
    /// string) and one colon. Close to the length of its compact JSON, without depending on how a writer prints numbers or
    /// escapes characters.
    public static func weight(_ value: JSONValue) -> Int {
        switch value {
        case .string(let text): return text.utf8.count + 2
        case .number: return 8
        case .bool(let flag): return flag ? 4 : 5
        case .null: return 4
        case .array(let items): return 2 + items.reduce(0) { $0 + weight($1) } + max(0, items.count - 1)
        case .object(let fields):
            return 2 + fields.reduce(0) { $0 + $1.key.utf8.count + 2 + 1 + weight($1.value) } + max(0, fields.count - 1)
        }
    }

    /// The largest whole number a variant's data may hold: the integers a double keeps exactly, the same for both readers.
    /// 2^53 itself is refused, because a reader that parses numbers as doubles reads 2^53 + 1 as 2^53 (review 4b, 17).
    public static let maximumWholeNumber = 9_007_199_254_740_991.0
    /// How deep a variant's data may nest: the variant itself is level 1, each object or array inside it one more.
    public static let maximumDepth = 32

    /// Why both readers might not keep `value` exactly, in words, or nil: a number that is not finite, a whole number
    /// beyond ±`maximumWholeNumber`, or objects and arrays nested deeper than `maximumDepth`.
    public static func dataProblem(_ value: JSONValue, depth: Int = 1) -> String? {
        switch value {
        case .number(let number):
            if !number.isFinite { return "expected a finite number" }
            return number.rounded() == number && abs(number) > maximumWholeNumber ? "a whole number beyond ±9007199254740991" : nil
        case .array(let items):
            return depth > maximumDepth ? "nested deeper than 32 levels" : firstProblem(items, depth: depth + 1)
        case .object(let fields):
            return depth > maximumDepth ? "nested deeper than 32 levels" : firstProblem(fields.sorted { $0.key < $1.key }.map(\.value), depth: depth + 1)
        case .string, .bool, .null:
            return nil
        }
    }

    /// Each value looked at once (a lazy `compactMap(...).first` asks twice per level, which doubles with each level).
    private static func firstProblem(_ values: [JSONValue], depth: Int) -> String? {
        for value in values { if let problem = dataProblem(value, depth: depth) { return problem } }
        return nil
    }

    /// The wire shape of `scenes` before decoding: exact keys and JSON types, the limits, and one scene per clip.
    static func validateWire(_ value: JSONValue) throws {
        func fail(_ reason: String, _ path: String) throws -> Never { try ProjectValidation.fail(reason, at: path) }
        func string(_ value: JSONValue?, _ path: String, pattern: String? = nil, max: Int = maximumTitle) throws -> String {
            // Unicode scalars, as on Windows (EnumerateRunes).
            guard case .string(let text) = value, !text.isEmpty, text.unicodeScalars.count <= max else { try fail("expected text", path) }
            if let pattern, text.range(of: pattern, options: .regularExpression) == nil { try fail("invalid value", path) }
            return text
        }
        let scenes = try ProjectValidation.array(value, at: "scenes")
        var ids = Set<String>(), clips = Set<String>()
        for (index, scene) in scenes.enumerated() {
            let path = "scenes/\(index)"
            let fields = try ProjectValidation.object(scene, required: ProjectScene.CodingKeys.allCases.map(\.stringValue).joined(separator: " "), at: path)
            if !ids.insert(try string(fields["id"], "\(path)/id", pattern: identifier)).inserted { try fail("duplicate scene id", path) }
            if !clips.insert(try string(fields["clipId"], "\(path)/clipId", pattern: identifier)).inserted { try fail("a second scene for one clip", path) }
            _ = try string(fields["title"], "\(path)/title")
            guard case .bool = fields["enabled"] else { try fail("expected boolean", "\(path)/enabled") }
            _ = try string(fields["asset"], "\(path)/asset", pattern: digest)
            let layers = try ProjectValidation.array(fields["layers"], at: "\(path)/layers").map { value -> ProjectScene.Layer in
                guard case .string(let name) = value, let layer = ProjectScene.Layer(rawValue: name) else { try fail("invalid value", "\(path)/layers") }
                return layer
            }
            guard !layers.isEmpty, zip(layers, layers.dropFirst()).allSatisfy({ $0 < $1 }) else {
                try fail("layers must be some of under, behind, front, in that order", "\(path)/layers")
            }
            let captionsKey = ProjectScene.CodingKeys.captions.stringValue
            guard case .string(let captions) = fields[captionsKey], ProjectScene.Captions(rawValue: captions) != nil else {
                try fail("invalid value", "\(path)/\(captionsKey)")
            }
            let beats = try ProjectValidation.array(fields["beats"], at: "\(path)/beats")
            guard beats.count <= maximumBeats else { try fail("too many beats", "\(path)/beats") }
            var beatIds = Set<String>()
            for (b, beat) in beats.enumerated() {
                let at = "\(path)/beats/\(b)"
                let beatFields = try ProjectValidation.object(beat, required: "id name firstWordId lastWordId startOffset endOffset", at: at)
                if !beatIds.insert(try string(beatFields["id"], "\(at)/id", pattern: identifier)).inserted { try fail("duplicate beat id", at) }
                _ = try string(beatFields["name"], "\(at)/name")
                _ = try string(beatFields["firstWordId"], "\(at)/firstWordId", max: 128)
                _ = try string(beatFields["lastWordId"], "\(at)/lastWordId", max: 128)
                for key in ["startOffset", "endOffset"] {
                    guard case .number(let seconds) = beatFields[key], seconds.isFinite, abs(seconds) <= maximumOffset else {
                        try fail("expected a number from -10 to 10", "\(at)/\(key)")
                    }
                }
            }
            let variants = try ProjectValidation.map(fields["variants"], at: "\(path)/variants")
            guard !variants.isEmpty else { try fail("expected at least one variant", "\(path)/variants") }
            for (shape, data) in variants {
                guard ClipShape(rawValue: shape) != nil else { try fail("unknown shape", "\(path)/variants") }
                let at = "\(path)/variants/\(shape)"
                guard case .object = data else { try fail("expected object", at) }
                guard weight(data) <= maximumVariantWeight else { try fail("variant over 256 KB", at) }
                if let problem = dataProblem(data) { try fail(problem, at) }
            }
        }
    }

    /// Rules that need the rest of the project: every scene's clip exists. The version is checked on the wire only
    /// (ADR-R61: changes in memory are never checked against the file's version).
    public static func validate(_ project: Project) throws {
        guard !project.scenes.isEmpty else { return }
        let clips = Set(project.edits.clips.map(\.id))
        for (index, scene) in project.scenes.enumerated() where !clips.contains(scene.clipId) {
            throw VoxClipError.projectUnreadable("scenes/\(index)/clipId: no such clip")
        }
    }

    /// Why `data`, the scene's data for `shape`, doesn't go with its beats, in words with the shape and the id, or nil
    /// (review 4b, 10): data that has `beats` needs one entry per beat of the scene, by id, no more and no fewer, or the
    /// page would get no times for a beat (and hide the captions over nothing) or times for none.
    public static func beatsProblem(_ scene: ProjectScene, shape: String, data: JSONValue) -> String? {
        guard case .object(let fields) = data, let entries = fields["beats"] else { return nil }
        guard case .array(let list) = entries else { return "The \(shape) data's beats are not a list." }
        var seen = Set<String>()
        for entry in list {
            guard case .object(let beat) = entry, case .string(let id) = beat["id"] else { return "The \(shape) data has a beat without an id." }
            guard scene.beats.contains(where: { $0.id == id }) else { return "The \(shape) data has a beat \u{201C}\(id)\u{201D} these graphics don't have." }
            guard seen.insert(id).inserted else { return "The \(shape) data has the beat \u{201C}\(id)\u{201D} twice." }
        }
        if let missing = scene.beats.first(where: { !seen.contains($0.id) }) { return "The \(shape) data has no beat \u{201C}\(missing.id)\u{201D}." }
        return nil
    }

    /// What editable timelines (FCPXML) and subtitle files say when a clip in them has graphics: they leave them out.
    public static let leftOutNotice = "Graphics stay out of editable timelines and subtitles. Export a video to keep them."

    /// `leftOutNotice` when any of `clipIDs` (nil: the full take) has a scene that is switched on, else nil.
    public static func leftOut(_ project: Project, clipIDs: [String?]) -> String? {
        clipIDs.contains { scene(of: $0, in: project)?.enabled == true } ? leftOutNotice : nil
    }

    /// The scene of `clipId`, if any.
    public static func scene(of clipId: String?, in project: Project) -> ProjectScene? {
        guard let clipId else { return nil }
        return project.scenes.first { $0.clipId == clipId }
    }
}
