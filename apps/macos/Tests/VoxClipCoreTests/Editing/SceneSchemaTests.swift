import Foundation
import Testing
@testable import VoxClipCore

/// Schema v11 (ADR-R64, editing.md §10.12): scenes and generated sounds, replayed from shared/fixtures/scenes/v11-cases.json
/// as the Windows Core does.
@Suite(.offlineFixtures) struct SceneSchemaTests {
    struct Cases: Decodable, Sendable {
        struct Case: Decodable, Sendable { let name: String; let keep: [String]; let writes: Int }
        struct Heaviest: Decodable, Sendable { let pointer: String; let key: String; let char: String; let length: Int; let weight: Int }
        let project: String
        let version: Int
        let previous: Int
        let fields: [String: String]
        let cases: [Case]
        let heaviestVariant: Heaviest
    }

    static func vectors() throws -> Cases { try JSONDecoder().decode(Cases.self, from: FixtureLoader.data("fixtures/scenes/v11-cases.json")) }
    static func golden() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/scenes/v11-project.voxclip")) as? [String: Any])
    }

    /// Sets (or with nil removes) the value at a JSON pointer; setting at an array's length appends.
    static func editing(_ value: Any, _ keys: ArraySlice<String>, _ newValue: Any?) -> Any {
        guard let key = keys.first else { return newValue ?? value }
        if var array = value as? [Any], let index = Int(key) {
            if keys.count == 1 {
                if let newValue { if index == array.count { array.append(newValue) } else { array[index] = newValue } } else { array.remove(at: index) }
            } else { array[index] = editing(array[index], keys.dropFirst(), newValue) }
            return array
        }
        guard var object = value as? [String: Any] else { return value }
        if keys.count == 1 { object[key] = newValue } else if let child = object[key] { object[key] = editing(child, keys.dropFirst(), newValue) }
        return object
    }
    static func pointer(_ text: String) -> ArraySlice<String> { text.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)[...] }

    /// A scene or a generated sound is read only at v11; the writer picks the lowest version the kept fields need (11, then
    /// 10 for change-row fields, otherwise the v8 frame of the agent thread), and an older reader refuses v11 as too new.
    @Test func scenesAndGeneratedSoundsNeedV11() throws {
        let vectors = try Self.vectors()
        for vector in vectors.cases {
            for version in [vectors.previous, vectors.version] {
                var document: Any = try Self.golden()
                for (name, path) in vectors.fields where !vector.keep.contains(name) { document = Self.editing(document, Self.pointer(path), nil) }
                var root = try #require(document as? [String: Any])
                root["schemaVersion"] = version
                let data = try JSONSerialization.data(withJSONObject: root)
                guard vector.writes <= version else {
                    #expect(throws: (any Error).self, "\(vector.name) read at v\(version)") { try ProjectJSON.decode(data) }
                    continue
                }
                let project = try ProjectJSON.decode(data)
                let written = try ProjectJSON.encode(project)
                let reread = try ProjectJSON.decode(written)
                #expect(reread.schemaVersion == vector.writes, "\(vector.name) written from v\(version)")
                #expect(reread.scenes == project.scenes && reread.clipEffects == project.clipEffects, "\(vector.name) keeps every field")
                #expect(try ProjectJSON.encode(reread) == written, "\(vector.name) round-trips")
            }
        }
        let raw = try ProjectJSON.decoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/\(vectors.project)"))
        #expect(throws: VoxClipError.projectTooNew) { try ProjectMigrations.checkVersion(raw, maximumSupportedVersion: vectors.previous) }
    }

    /// The golden project reads into the typed scene and sound, the way the page and package 6c will use them.
    @Test func theGoldenSceneReadsTyped() throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip"))
        let scene = try #require(project.scenes.first)
        #expect(project.scenes.count == 1 && scene.clipId == "clip-main" && scene.enabled && scene.captions == .shown)
        #expect(scene.layers == [.behind, .front] && scene.shapes == [.landscape, .portrait])
        #expect(scene.beats.map(\.id) == ["intro", "chart"] && scene.beats[0].startOffset == -0.2 && scene.beats[1].lastWordId == "w12")
        #expect(scene.variant(for: .square) == nil)
        #expect(ProjectScenes.scene(of: "clip-main", in: project) == scene && ProjectScenes.scene(of: "clip-two", in: project) == nil)
        let sound = try #require(project.clipEffects.first?.sound)
        #expect(sound.source == .generated && sound.kind == .riser && sound.settings?.peakDb == -18 && sound.durationSeconds == 1)
    }

    /// Both readers refuse each malformed scene and generated sound.
    @Test func malformedScenesAndSoundsAreRefused() throws {
        let all = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/scenes/v11-cases.json")) as? [String: Any])
        let cases = try #require((all["malformed"] as? [String: Any])?["cases"] as? [[String: Any]])
        #expect(cases.count >= 30)
        for vector in cases {
            var document: Any = try Self.golden()
            for path in vector["remove"] as? [String] ?? [] { document = Self.editing(document, Self.pointer(path), nil) }
            for (path, value) in vector["set"] as? [String: Any] ?? [:] { document = Self.editing(document, Self.pointer(path), value) }
            let data = try JSONSerialization.data(withJSONObject: document)
            #expect(throws: (any Error).self, "\(vector["name"] ?? "")") { try ProjectJSON.decode(data) }
        }
    }

    /// Both readers read each accepted edit (a tick in the shortest timeline item, package 6c), and save it unchanged.
    @Test func acceptedScenesAndSoundsAreRead() throws {
        let all = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/scenes/v11-cases.json")) as? [String: Any])
        let cases = try #require((all["accepted"] as? [String: Any])?["cases"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for vector in cases {
            var document: Any = try Self.golden()
            for path in vector["remove"] as? [String] ?? [] { document = Self.editing(document, Self.pointer(path), nil) }
            for (path, value) in vector["set"] as? [String: Any] ?? [:] { document = Self.editing(document, Self.pointer(path), value) }
            let data = try JSONSerialization.data(withJSONObject: document)
            #expect(throws: Never.self, "\(vector["name"] ?? "")") {
                let read = try ProjectJSON.decode(data)
                #expect(try ProjectJSON.decode(ProjectJSON.encode(read)) == read)
            }
        }
    }

    /// An old project never fails to open over a title (review of 6c, finding 2): a bundled sound's title over 200 Unicode
    /// scalars is shortened while reading, at a whole character, saved so and read back the same. Scalars are compared,
    /// not Strings (Swift's == takes a decomposed é for a composed one).
    @Test func aLongLegacySoundTitleIsShortenedWhileReading() throws {
        let all = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/scenes/v11-cases.json")) as? [String: Any])
        let cases = try #require((all["legacyTitles"] as? [String: Any])?["cases"] as? [[String: Any]])
        #expect(cases.count == 2)
        for vector in cases {
            let name = "\(vector["name"] ?? "")", title = try #require(vector["title"] as? String)
            var document: Any = try Self.golden()
            for path in vector["remove"] as? [String] ?? [] { document = Self.editing(document, Self.pointer(path), nil) }
            for (path, value) in vector["set"] as? [String: Any] ?? [:] { document = Self.editing(document, Self.pointer(path), value) }
            let read = try JSONProjectStore.decode(JSONSerialization.data(withJSONObject: document))
            #expect(read.schemaVersion == 10, "\(name)")
            #expect(Array(read.clipEffects.first?.sound?.title.unicodeScalars ?? .init()) == Array(title.unicodeScalars), "\(name)")
            let again = try JSONProjectStore.decode(JSONProjectStore.encode(read))
            #expect(Array(again.clipEffects.first?.sound?.title.unicodeScalars ?? .init()) == Array(title.unicodeScalars), "\(name)")
        }
    }

    /// One integer rule on both platforms: a whole variation is read however it is written. The replay above writes its
    /// edits through JSONSerialization, which writes 1.0 as 1, so this one edits the file's text.
    @Test func aWholeVariationIsReadHoweverItIsWritten() throws {
        let text = try #require(String(data: FixtureLoader.data("fixtures/scenes/v11-project.voxclip"), encoding: .utf8))
        for (written, variation) in [("1.0", 1 as Int?), ("1e0", 1), ("1.5", nil)] {
            let edited = text.replacingOccurrences(of: "\"variation\": 0", with: "\"variation\": \(written)")
            #expect(edited != text)
            if let variation {
                let project = try ProjectJSON.decode(Data(edited.utf8))
                #expect(project.clipEffects.first?.sound?.settings?.variation == variation, "\(written)")
            } else {
                #expect(throws: (any Error).self, "\(written)") { try ProjectJSON.decode(Data(edited.utf8)) }
            }
        }
    }

    /// A variant weighs at most 262,144 (`ProjectScenes.weight`, UTF-8 bytes): the limit is read and saved, one more
    /// two-byte character is refused.
    @Test func theHeaviestVariantIsReadAndOneMoreCharacterIsNot() throws {
        let heaviest = try Self.vectors().heaviestVariant
        func project(_ length: Int) throws -> Data {
            try JSONSerialization.data(withJSONObject: Self.editing(try Self.golden(), Self.pointer(heaviest.pointer),
                                                                    [heaviest.key: String(repeating: heaviest.char, count: length)]))
        }
        let read = try ProjectJSON.decode(project(heaviest.length))
        let variant = try #require(read.scenes.first?.variant(for: .square))
        #expect(ProjectScenes.weight(variant) == heaviest.weight && heaviest.weight == ProjectScenes.maximumVariantWeight)
        #expect(try ProjectJSON.decode(ProjectJSON.encode(read)).scenes == read.scenes)
        #expect(throws: (any Error).self) { try ProjectJSON.decode(project(heaviest.length + 1)) }
    }

    /// What both readers keep exactly (review 4b, 17): whole numbers within ±(2^53 − 1), fractions and 32 levels are read,
    /// saved and read back the same; a number no double holds is refused, and so is an edit that would save 2^53.
    @Test func theKeptVariantComesBackTheSame() throws {
        let all = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/scenes/v11-cases.json")) as? [String: Any])
        let kept = try #require(all["keptVariant"] as? [String: Any])
        let pointer = try #require(kept["pointer"] as? String), value = try #require(kept["value"])
        let data = try JSONSerialization.data(withJSONObject: Self.editing(try Self.golden(), Self.pointer(pointer), value))
        let expected = try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: value))
        let read = try ProjectJSON.decode(data)
        #expect(read.scenes.first?.variant(for: .square) == expected)
        #expect(try ProjectJSON.decode(JSONProjectStore.encodeForSave(read)).scenes.first?.variant(for: .square) == expected)
        let tooBig = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "9007199254740991", with: "1e400")
        #expect(throws: (any Error).self) { try ProjectJSON.decode(Data(tooBig.utf8)) }
        for refused: JSONValue in [.object(["ref": .number(9_007_199_254_740_992)]), .object(["deep": (1...32).reduce(JSONValue.array([])) { inner, _ in .array([inner]) }])] {
            #expect(throws: SceneEditRefusal.self) { try ProjectScenes.apply(.setVariant(clipId: "clip-main", shape: .square, data: refused), to: read) }
        }
    }

    @Test func weightCountsLikeCompactJSON() {
        let value: JSONValue = .object(["a": .array([.number(1), .bool(true), .bool(false), .null]), "é": .string("x")])
        // {"a":[8,4,5,4],"é":"x"}: 2 + (1+3 + 2+8+4+5+4+3) + 1 + (2+3 + 3)
        #expect(ProjectScenes.weight(value) == 2 + (1 + 3 + (2 + 8 + 4 + 5 + 4 + 3)) + 1 + (2 + 3 + 3))
    }

    /// Removing a clip takes its scene in the same step, so the file stays valid (editing.md §10.12).
    @Test func removingAClipTakesItsScene() throws {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip"))
        try project.applyEditing(.removeClip(id: "clip-main"))
        #expect(project.scenes.isEmpty && !project.edits.clips.contains { $0.id == "clip-main" })
        #expect(try ProjectJSON.decode(ProjectJSON.encode(project)).scenes.isEmpty)
    }

    /// A generated sound has no file: the render makes it from its settings (package 6c).
    /// The project's sound kinds are the built-in sounds (music spec), with their lengths.
    @Test func generatedSoundKindsAreTheBuiltInSounds() {
        #expect(ClipEffect.Sound.Kind.allCases.map(\.rawValue) == BuiltInSound.allCases.map(\.rawValue))
        for kind in ClipEffect.Sound.Kind.allCases { #expect(kind.lengthRange == BuiltInSound(rawValue: kind.rawValue)?.lengthRange) }
    }

    @Test func generatedSoundsNeedNoFile() throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip"))
        let input = try #require(ClipEffectsRenderInput.resolve(project: project, clipID: "clip-main", dataRoot: FileManager.default.temporaryDirectory,
                                                                shared: nil))
        #expect(input.soundURLs.isEmpty)
        #expect(input.audio.filter { $0.sound?.builtIn != nil }.map(\.id) == ["fx-riser-1"])
    }
}
