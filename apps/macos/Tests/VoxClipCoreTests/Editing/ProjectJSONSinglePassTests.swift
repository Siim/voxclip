import Foundation
import Testing
@testable import VoxClipCore

/// Opening a project parses its JSON once and saving validates it once, with the same answers as before: the same
/// accepted and refused documents, the same errors and byte-identical saved files (speed audit F8). The reference functions
/// below are the open and save paths as they were, kept here to compare against.
@Suite(.offlineFixtures)
struct ProjectJSONSinglePassTests {
    // MARK: Reference: the paths before the change

    /// Thrown in place of `JSONSerialization`'s own error, so a comparison can tell it apart.
    private struct ReferenceSerializationError: Error {}

    private static func referenceProjectJSONDecode(_ data: Data) throws -> Project {
        let document: [String: Any]?
        do { document = try JSONSerialization.jsonObject(with: data) as? [String: Any] } catch { throw ReferenceSerializationError() }
        let raw = try ProjectJSON.decoder().decode(JSONValue.self, from: data)
        try ProjectMigrations.checkVersion(raw)
        if let version = document?["schemaVersion"] as? Int, version >= 3 {
            func contains(_ object: [String: Any], _ keys: [String]) -> Bool { keys.allSatisfy { object.keys.contains($0) } }
            guard let voice = document?["voiceLab"] as? [String: Any],
                  let clean = voice["cleanAudio"] as? [String: Any],
                  contains(clean, ["mode", "assetId", "mix"]),
                  let segments = voice["segments"] as? [[String: Any]] else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab render policy") }
            let recipeKeys = ["audio", "words", "outDuration", "seed", "chunks", "roomTone", "seams", "video", "qa", "provenance", "cost", "voiceSource", "voiceRefId", "consentVerifiedAt"]
            let qaKeys = ["transcriptTokens", "transcriptExact", "transcriptMatch", "lufsJumpLu", "peakDbfs", "speakerScore", "speakerThreshold", "speakerModel", "speakerPassed"]
            let videoKeys = ["mode", "sourceStartSample", "sourceEndSample", "outputSamples", "retimeFactor", "zoom", "faceX", "faceY",
                             "assetId", "provider", "model", "requestId", "windowStartSample", "windowEndSample", "syncMode"]
            for segment in segments {
                guard let candidates = segment["candidates"] as? [[String: Any]] else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab candidates") }
                for candidate in candidates {
                    if let rejected = candidate["rejected"], !(rejected is NSNull), candidate["recipe"] == nil { continue }
                    guard let recipe = candidate["recipe"] as? [String: Any], contains(recipe, recipeKeys),
                          let qa = recipe["qa"] as? [String: Any], contains(qa, qaKeys),
                          let video = recipe["video"] as? [String: Any], contains(video, videoKeys) else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab render recipe") }
                }
            }
        }
        try ProjectValidation.validate(raw)
        let project = try ProjectJSON.decoder().decode(Project.self, from: data)
        for (index, source) in (project.media.spokenSources ?? []).enumerated() {
            try ProjectValidation.validateTranscript(source.transcript, normalizeWordText: true, at: "media/spokenSources/\(index)/transcript")
        }
        try ProjectJSON.validate(project)
        return project
    }

    private static func referenceStoreDecode(_ data: Data) throws -> (Project, [String]) {
        do {
            let raw = try JSONDecoder().decode(JSONValue.self, from: data)
            try ProjectMigrations.checkVersion(raw)
            try ProjectValidation.validate(raw)
            var project = try referenceProjectJSONDecode(data)
            if project.transcript != nil {
                for index in project.transcript!.words.indices {
                    project.transcript!.words[index].text = EditingPrimitives.nfc(project.transcript!.words[index].text)
                }
            }
            if var spoken = project.media.spokenSources {
                for index in spoken.indices {
                    for word in spoken[index].transcript.words.indices {
                        spoken[index].transcript.words[word].text = EditingPrimitives.nfc(spoken[index].transcript.words[word].text)
                    }
                }
                project.media.spokenSources = spoken
            }
            project.edits.corrections = project.edits.corrections.mapValues(EditingPrimitives.nfc)
            try ProjectValidation.validateModel(project)
            let cleaned = JSONProjectStore.cleanReferences(project)
            return (cleaned.project, cleaned.warnings)
        } catch let error as VoxClipError { throw error }
        catch let error as VoiceLabProjectError { throw error }
        catch let error as DecodingError { throw JSONProjectStore.decodingFailure(error) }
        catch { throw VoxClipError.projectUnreadable("/: invalid project document") }
    }

    private static func referenceEncode(_ project: Project, minimumVersion: Int) throws -> Data {
        var snapshot = try ProjectMigrations.forWriting(JSONProjectStore.pruneAIResults(JSONProjectStore.cleanReferences(project).project), minimumVersion: minimumVersion)
        let clock = ProjectClock.build(snapshot)
        let words = clock.words
        let pauses = try clock.pauses(thresholdSeconds: snapshot.edits.pauseThresholdSeconds)
        let cutWords = Set(snapshot.edits.cutWordIds), cutPauses = Set(snapshot.edits.cutPauseIds)
        snapshot.edits.cutWordIds = words.map(\.id).filter { cutWords.contains($0) }
        snapshot.edits.cutPauseIds = pauses.map(\.id).filter { cutPauses.contains($0) }
        var encoded = try minimumVersion == 1 ? ProjectJSON.encode(snapshot) : ProjectJSON.encodePrepared(snapshot)
        let raw = try JSONDecoder().decode(JSONValue.self, from: encoded)
        try ProjectValidation.validate(raw)
        try ProjectValidation.validateModel(snapshot)
        encoded.append(10)
        guard let text = String(data: encoded, encoding: .utf8), let edits = text.range(of: "\n  \"edits\" : {"),
              let key = text[edits.upperBound...].range(of: "\n    \"corrections\" : {") else { return encoded }
        let corrections = try ProjectJSON.decoder().decode(Project.self, from: encoded).edits.corrections
        if corrections.isEmpty { return encoded }
        guard let end = text[key.upperBound...].range(of: "\n    }") else { return encoded }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let ids = words.map(\.id)
        let ordered = ids.filter { corrections[$0] != nil } + corrections.keys.filter { !ids.contains($0) }.sorted()
        let lines = try ordered.map { id in
            "      " + String(decoding: try encoder.encode(id), as: UTF8.self) + " : " + String(decoding: try encoder.encode(corrections[id]!), as: UTF8.self)
        }
        var result = text
        result.replaceSubrange(key.upperBound..<end.lowerBound, with: "\n" + lines.joined(separator: ",\n"))
        return Data(result.utf8)
    }

    // MARK: Documents

    /// Every project document in the shared fixtures, accepted and refused: the `.voxclip` files as they are on disk, each
    /// object with a `format` of "voxclip-project…" inside any fixture file (re-encoded), and the editing vectors' documents
    /// with their `set` changes applied (most of them refused).
    private static func fixtureDocuments() throws -> [(name: String, data: Data)] {
        let root = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var files: [URL] = []
        for case let url as URL in enumerator where ["voxclip", "json"].contains(url.pathExtension) { files.append(url) }
        files.sort { $0.path < $1.path }
        var documents: [(name: String, data: Data)] = []
        func collect(_ value: JSONValue, _ name: String) throws {
            switch value {
            case .object(let object):
                if case .string(let format)? = object["format"], format.hasPrefix("voxclip-project") {
                    documents.append((name, try JSONEncoder().encode(value)))
                }
                for (key, child) in object.sorted(by: { $0.key < $1.key }) { try collect(child, name + "/" + key) }
            case .array(let array):
                for (index, child) in array.enumerated() { try collect(child, name + "/\(index)") }
            default: break
            }
        }
        func setting(_ value: JSONValue, _ keys: ArraySlice<String>, to replacement: JSONValue) -> JSONValue {
            guard let key = keys.first else { return replacement }
            switch value {
            case .object(var object):
                object[key] = setting(object[key] ?? .null, keys.dropFirst(), to: replacement)
                return .object(object)
            case .array(var array):
                guard let index = Int(key), array.indices.contains(index) else { return value }
                array[index] = setting(array[index], keys.dropFirst(), to: replacement)
                return .array(array)
            default: return value
            }
        }
        for url in files {
            let name = url.path.replacingOccurrences(of: root.path + "/", with: "")
            let data = try Data(contentsOf: url)
            if url.pathExtension == "voxclip" { documents.append((name, data)) }
            guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            if url.pathExtension == "json" { try collect(value, name) }
            // Editing vectors: a document path and the changes that make it refused (or still valid).
            guard case .object(let vector) = value, case .object(let input)? = vector["input"],
                  case .string(let path)? = input["projectPath"], case .array(let sets)? = input["set"] else { continue }
            // Repository-relative ("shared/fixtures/…").
            let repository = root.deletingLastPathComponent().deletingLastPathComponent()
            var document = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: repository.appendingPathComponent(path)))
            for operation in sets {
                guard case .object(let change) = operation, case .string(let target)? = change["path"], let replacement = change["value"] else { continue }
                document = setting(document, target.split(separator: "/").map(String.init)[...], to: replacement)
            }
            documents.append((name + " (set)", try JSONEncoder().encode(document)))
        }
        return documents
    }

    /// Documents aimed at where the old and new readers could differ: the Voice Lab wire check (keys missing, null,
    /// of another type, rejected candidates), duplicate keys, `schemaVersion` written as a decimal or a boolean, and input
    /// that is not one JSON object.
    private static func edgeDocuments() throws -> [(name: String, data: Data)] {
        let base = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/voice-lab/lipsync-render-v3.voxclip"))
        /// `value` with the item at `path` replaced, or removed when `replacement` is nil.
        func edit(_ value: JSONValue, _ path: ArraySlice<String>, _ replacement: JSONValue?) -> JSONValue {
            guard let key = path.first else { return replacement ?? .null }
            switch value {
            case .object(var object):
                if path.count == 1, replacement == nil { object[key] = nil } else { object[key] = edit(object[key] ?? .null, path.dropFirst(), replacement) }
                return .object(object)
            case .array(var array):
                guard let index = Int(key), array.indices.contains(index) else { return value }
                array[index] = edit(array[index], path.dropFirst(), replacement)
                return .array(array)
            default: return value
            }
        }
        let sorted = JSONEncoder()
        sorted.outputFormatting = [.sortedKeys]
        func document(_ path: String, _ replacement: JSONValue?) throws -> Data {
            try sorted.encode(edit(base, path.split(separator: "/").map(String.init)[...], replacement))
        }
        let candidate = "voiceLab/segments/0/candidates/0"
        var documents: [(name: String, data: Data)] = [
            ("cleanAudio without mix", try document("voiceLab/cleanAudio/mix", nil)),
            ("cleanAudio mix null", try document("voiceLab/cleanAudio/mix", .null)),
            ("cleanAudio an array", try document("voiceLab/cleanAudio", .array([]))),
            ("no voiceLab", try document("voiceLab", nil)),
            ("segments null", try document("voiceLab/segments", .null)),
            ("segments hold a number", try document("voiceLab/segments/1", .number(1))),
            ("no candidates", try document("voiceLab/segments/0/candidates", nil)),
            ("candidates hold null", try document("voiceLab/segments/0/candidates/1", .null)),
            ("recipe without qa.speakerPassed", try document(candidate + "/recipe/qa/speakerPassed", nil)),
            ("recipe without video.syncMode", try document(candidate + "/recipe/video/syncMode", nil)),
            ("recipe null", try document(candidate + "/recipe", .null)),
            ("recipe qa a string", try document(candidate + "/recipe/qa", .string("x"))),
        ]
        let rejected = edit(base, candidate.split(separator: "/").map(String.init)[...] + ["rejected"], .string("speaker"))
        documents.append(("rejected, no recipe", try sorted.encode(edit(rejected, candidate.split(separator: "/").map(String.init)[...] + ["recipe"], nil))))
        documents.append(("rejected null, no recipe", try document(candidate + "/recipe", nil)))
        documents.append(("rejected, recipe null", try sorted.encode(edit(rejected, candidate.split(separator: "/").map(String.init)[...] + ["recipe"], .null))))
        // The compact sorted encoding, edited as text for what a JSONValue can't hold.
        let text = String(decoding: try sorted.encode(base), as: UTF8.self)
        func replacing(_ target: String, with replacement: String) -> Data {
            #expect(text.contains(target), "edge document anchor \(target)")
            return Data(text.replacingOccurrences(of: target, with: replacement).utf8)
        }
        documents.append(("voiceLab twice, a stub first", Data(("{\"voiceLab\":{}," + text.dropFirst()).utf8)))
        documents.append(("voiceLab twice, a stub last", Data((text.dropLast() + ",\"voiceLab\":{}}").utf8)))
        documents.append(("schemaVersion twice", Data(("{\"schemaVersion\":2," + text.dropFirst()).utf8)))
        documents.append(("schemaVersion 3.0", replacing("\"schemaVersion\":3", with: "\"schemaVersion\":3.0")))
        documents.append(("schemaVersion 3e0", replacing("\"schemaVersion\":3", with: "\"schemaVersion\":3e0")))
        documents.append(("schemaVersion 3.0000000000000001", replacing("\"schemaVersion\":3", with: "\"schemaVersion\":3.0000000000000001")))
        documents.append(("schemaVersion true", replacing("\"schemaVersion\":3", with: "\"schemaVersion\":true")))
        documents.append(("trailing garbage", Data((text + " {}").utf8)))
        documents.append(("trailing comma", Data((text.dropLast() + ",}").utf8)))
        for bad in ["", "{", "\"fragment\"", "[]", "null", "123", "{\"format\": \"voxclip-project\", \"schemaVersion\": 3}"] {
            documents.append(("text \(bad)", Data(bad.utf8)))
        }
        return documents
    }

    // MARK: Tests

    #if DEBUG // `ProjectJSONCounters.measure` is DEBUG only; the fixture comparison below runs in Release too.
    @Test func openParsesOnceAndSaveValidatesOnce() throws {
        let data = try FixtureLoader.data("fixtures/agent-chat/v10-project.voxclip")
        let (stored, storeCounts) = try ProjectJSONCounters.measure { try JSONProjectStore.decodeReportingWarnings(data) }
        #expect(storeCounts == .init(parses: 1, rawValidations: 1, projectDecodes: 1), "opening through the store: \(storeCounts)")
        let (direct, directCounts) = try ProjectJSONCounters.measure { try ProjectJSON.decode(data) }
        #expect(directCounts == .init(parses: 1, rawValidations: 1, projectDecodes: 1), "ProjectJSON.decode: \(directCounts)")
        #expect(direct.id == stored.0.id)

        var project = try JSONProjectStore.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let ids = try #require(project.transcript?.words.map(\.id))
        try #require(ids.count > 10)
        project.edits.corrections = [ids[10]: "later word", ids[1]: "earlier \"quote\" }"]
        for minimumVersion in [1, ProjectMigrations.frameVersion] {
            let (saved, saveCounts) = try ProjectJSONCounters.measure {
                try minimumVersion == 1 ? JSONProjectStore.encode(project) : JSONProjectStore.encodeForSave(project)
            }
            // The written bytes are decoded once as a project, as before (review 2b B2): a save never writes what can't open.
            #expect(saveCounts == .init(parses: 1, rawValidations: 1, projectDecodes: 1), "saving at v\(minimumVersion)+: \(saveCounts)")
            #expect(saved == (try Self.referenceEncode(project, minimumVersion: minimumVersion)))
            let text = String(decoding: saved, as: UTF8.self)
            let first = try #require(text.range(of: "\"\(ids[1])\" : \"earlier"))
            let second = try #require(text.range(of: "\"\(ids[10])\" : \"later"))
            #expect(first.lowerBound < second.lowerBound, "corrections in transcript order")
            // Controls: a direct decode or validation is counted where it happens, whoever calls it (review 2b B11).
            let (_, decodes) = try ProjectJSONCounters.measure { try ProjectJSON.decoder().decode(Project.self, from: saved) }
            #expect(decodes.projectDecodes == 1, "a direct decode of the saved bytes: \(decodes)")
            let raw = try ProjectJSON.decoder().decode(JSONValue.self, from: saved)
            let (_, validations) = try ProjectJSONCounters.measure { try ProjectValidation.validate(raw) }
            #expect(validations.rawValidations == 1, "a direct validation: \(validations)")
        }
    }

    #endif

    /// Every fixture document and edge case opens to the same project, warnings and saved bytes as before, or is refused
    /// with the same error. Through `ProjectJSON.decode`, input that was never a JSON object was refused by
    /// `JSONSerialization` before; it is still refused.
    @Test func everyDocumentGivesTheSameAnswerAsBefore() throws {
        let documents = try Self.fixtureDocuments() + Self.edgeDocuments()
        #expect(documents.count > 100)
        var opened = 0, refused = 0, saved = 0
        for (name, data) in documents {
            switch (Result { try Self.referenceProjectJSONDecode(data) }, Result { try ProjectJSON.decode(data) }) {
            case (.success(let expected), .success(let actual)): #expect(actual == expected, "\(name): ProjectJSON.decode")
            case (.failure(let expected), .failure(let actual)):
                if !(expected is ReferenceSerializationError) {
                    #expect(String(reflecting: actual) == String(reflecting: expected), "\(name): ProjectJSON.decode error")
                }
            case (let expected, let actual): Issue.record("\(name): ProjectJSON.decode was \(expected), now \(actual)")
            }
            switch (Result { try Self.referenceStoreDecode(data) }, Result { try JSONProjectStore.decodeReportingWarnings(data) }) {
            case (.success(let expected), .success(let actual)):
                opened += 1
                #expect(actual.0 == expected.0 && actual.1 == expected.1, "\(name): store open")
                for minimumVersion in [1, ProjectMigrations.frameVersion] {
                    let reference = Result { try Self.referenceEncode(expected.0, minimumVersion: minimumVersion) }
                    let current = Result { try minimumVersion == 1 ? JSONProjectStore.encode(actual.0) : JSONProjectStore.encodeForSave(actual.0) }
                    switch (reference, current) {
                    case (.success(let expected), .success(let actual)): saved += 1; #expect(actual == expected, "\(name): saved bytes at v\(minimumVersion)+")
                    case (.failure(let expected), .failure(let actual)):
                        #expect(String(reflecting: actual) == String(reflecting: expected), "\(name): save error at v\(minimumVersion)+")
                    case (let expected, let actual): Issue.record("\(name): save at v\(minimumVersion)+ was \(expected), now \(actual)")
                    }
                }
            case (.failure(let expected), .failure(let actual)):
                refused += 1
                #expect(String(reflecting: actual) == String(reflecting: expected), "\(name): store error")
            case (let expected, let actual): Issue.record("\(name): store open was \(expected), now \(actual)")
            }
        }
        #expect(opened > 30 && refused > 20 && saved > 60, "opened \(opened), refused \(refused), saved \(saved)")
    }
}
