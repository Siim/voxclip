import Foundation
import Testing
@testable import VoxClipCore

private actor SettingsDebounceClock {
    private(set) var scheduled = 0
    private(set) var finished: Set<Int> = []
    private var waiters: [Int: TestContinuation<Void>] = [:]
    func sleep() async throws {
        let index = scheduled
        scheduled += 1
        defer { finished.insert(index) }
        await withTestDeadline { waiters[index] = $0 }
        try Task.checkCancellation()
    }
    func advance(_ index: Int) { waiters.removeValue(forKey: index)?.resume() }
}

@Suite(.offlineFixtures) struct EditingPersistence {
    @Test func cutEdgesOpenTheV8FrameWithoutAThread() throws {
        var project = try project()
        #expect(project.schemaVersion == 1 && project.edits.cutWordIds.contains("w2"))
        project.edits.cutEdges = ["w2": 0.66]
        let v8 = try ProjectJSON.encode(project)
        let reloaded = try ProjectJSON.decode(v8)
        #expect(reloaded.schemaVersion == 8 && reloaded.agentThread == nil && reloaded.edits.cutEdges == ["w2": 0.66])
        #expect(try ProjectJSON.encode(reloaded) == v8)
        #expect(throws: VoxClipError.projectTooNew) {
            try ProjectMigrations.checkVersion(ProjectJSON.decoder().decode(JSONValue.self, from: v8), maximumSupportedVersion: 7)
        }
        var restored = reloaded
        restored.edits.cutEdges = [:]
        let left = try ProjectJSON.encode(restored)
        #expect(try ProjectJSON.decode(left).schemaVersion == TimelineEditFields.version)
        #expect(try #require(JSONSerialization.jsonObject(with: left) as? [String: Any])["agentThread"] == nil)
        var document = try #require(JSONSerialization.jsonObject(with: v8) as? [String: Any])
        document["schemaVersion"] = 6
        #expect(throws: (any Error).self) { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document)) }
    }

    @Test func aSpokenProjectLeavesV8AtV7AndKeepsAThreadAtV8() throws {
        var spoken = try ProjectJSON.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
        let v7 = try ProjectJSON.encode(spoken)
        var words = try #require(spoken.transcript?.words)
        words[1].start = 0.5
        spoken.transcript?.words = words
        spoken.edits.cutWordIds = ["w2", "r2.w2"]
        spoken.edits.cutEdges = ["w2": 0.48]
        let cut = try ProjectJSON.decode(ProjectJSON.encode(spoken))
        #expect(cut.schemaVersion == 8 && cut.agentThread == nil)
        var restored = cut
        restored.edits.cutEdges = [:]
        #expect(try ProjectJSON.decode(ProjectJSON.encode(restored)).schemaVersion == 7)
        restored.agentThread = AgentThread(id: "th-kept")
        let threaded = try ProjectJSON.decode(ProjectJSON.encode(restored))
        #expect(threaded.schemaVersion == 8)
        #expect(try ProjectJSON.decode(v7).schemaVersion == 7)
    }

    @Test func recordingNotesPromoteOnlyOnUse() throws {
        let legacy = try FixtureLoader.data("fixtures/recordings/two-recordings.voxclip")
        let fixture = try FixtureLoader.data("fixtures/projects/recording-notes.json")
        let fields = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        var wire = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        wire["schemaVersion"] = 9
        wire["notes"] = fields["notes"]
        let data = try JSONSerialization.data(withJSONObject: wire)
        #expect(throws: VoxClipError.projectTooNew) {
            try ProjectMigrations.checkVersion(ProjectJSON.decoder().decode(JSONValue.self, from: data), maximumSupportedVersion: 8)
        }
        var loaded = try ProjectJSON.decode(data)
        loaded.schemaVersion = 7
        let written = try ProjectJSON.encode(loaded)
        let result = try #require(JSONSerialization.jsonObject(with: written) as? [String: Any])
        #expect(result["schemaVersion"] as? Int == 9)
        #expect(result["notes"] as? NSArray == fields["notes"] as? NSArray)
        var removable = try ProjectJSON.decode(written)
        removable.edits = ProjectEdits()
        let recording = try #require(removable.notes.first?.recordingKey)
        let removed = try RecordingEdits.apply(.removeSpokenSource(key: recording), project: removable).get().project
        #expect(removed.notes.isEmpty)
        #expect(try ProjectJSON.decode(ProjectJSON.encode(removed)).schemaVersion == 8)
        wire.removeValue(forKey: "notes")
        wire["schemaVersion"] = 7
        #expect(try ProjectJSON.decode(ProjectJSON.encode(ProjectJSON.decode(JSONSerialization.data(withJSONObject: wire)))).schemaVersion == 7)
    }

    @Test func agentThreadPromotesOnlyOnUse() throws {
        let original = try ContextDemoProject.upgradeToV4(project())
        let legacy = try ProjectJSON.encode(original)
        #expect(try ProjectJSON.encode(ProjectJSON.decode(legacy)) == legacy)
        var document = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        document["schemaVersion"] = 8
        document["agentThread"] = ["id": "th-test", "mode": "propose", "turns": []]
        let data = try JSONSerialization.data(withJSONObject: document)
        let roundTrip = try ProjectJSON.encode(ProjectJSON.decode(data))
        #expect(try ProjectJSON.encode(ProjectJSON.decode(roundTrip)) == roundTrip)
        #expect(throws: VoxClipError.projectTooNew) {
            try ProjectMigrations.checkVersion(ProjectJSON.decoder().decode(JSONValue.self, from: data), maximumSupportedVersion: 7)
        }
        var spoken = try ProjectJSON.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
        let v7 = try ProjectJSON.encode(spoken)
        #expect(try ProjectJSON.decode(v7).schemaVersion == 7)
        #expect(try ProjectJSON.encode(ProjectJSON.decode(v7)) == v7)
        spoken.agentThread = AgentThread(id: "th-companions")
        let v8 = try ProjectJSON.decode(ProjectJSON.encode(spoken))
        #expect(v8.schemaVersion == 8)
        #expect(v8.media.spokenSources == spoken.media.spokenSources)
    }

    @Test func anUnchangedV8ProjectSavesIdenticalBytes() throws {
        let fixture = try FixtureLoader.data("fixtures/projects/writer/pending-turn.macos.voxclip")
        let opened = try ProjectJSON.decode(fixture)
        #expect(opened.schemaVersion == 8)
        #expect(opened.notes.isEmpty)
        let saved = try JSONProjectStore.encodeForSave(opened)
        #expect(saved == fixture)
    }

    @Test func changeRowClipsWriteAndReadOnlySchemaVersion10() throws {
        struct Case: Decodable {
            let name: String, clipId: Bool, previousLabel: Bool
            let notes: Bool?, written: Int?, schemaVersion: Int?, opens: Bool?, tooNew: Bool?
        }
        struct Vector: Decodable { let project: String, note: RecordingNote, writer: [Case], reader: [Case] }
        let vector = try ProjectJSON.decoder().decode(Vector.self, from: FixtureLoader.data("fixtures/agent-chat/change-clip-versions.json"))
        let golden = try FixtureLoader.data(vector.project)
        let opened = try ProjectJSON.decode(golden)
        #expect(opened.schemaVersion == 10)
        #expect(opened.agentThread?.turns[0].changes[0].clipId == "clip-main")
        for item in vector.writer {
            var project = opened
            project.agentThread?.turns[0].changes[0].clipId = item.clipId ? "clip-main" : nil
            project.agentThread?.turns[0].changes[0].previousLabel = item.previousLabel ? "Captions on" : nil
            project.notes = item.notes == true ? [vector.note] : []
            let saved = try ProjectJSON.decode(JSONProjectStore.encodeForSave(project))
            #expect(saved.schemaVersion == item.written, "\(item.name)")
            #expect(saved.agentThread == project.agentThread, "\(item.name)")
        }
        let original = try #require(JSONSerialization.jsonObject(with: golden) as? [String: Any])
        for item in vector.reader {
            var raw = original
            var thread = try #require(raw["agentThread"] as? [String: Any])
            var turns = try #require(thread["turns"] as? [[String: Any]])
            var changes = try #require(turns[0]["changes"] as? [[String: Any]])
            changes[0]["clipId"] = item.clipId ? "clip-main" : nil
            changes[0]["previousLabel"] = item.previousLabel ? "Captions on" : nil
            turns[0]["changes"] = changes
            thread["turns"] = turns
            raw["agentThread"] = thread
            raw["schemaVersion"] = item.schemaVersion
            let data = try JSONSerialization.data(withJSONObject: raw)
            if item.tooNew == true {
                #expect(throws: VoxClipError.projectTooNew, "\(item.name)") { try ProjectJSON.decode(data) }
            } else if item.opens == true {
                #expect((try? ProjectJSON.decode(data)) != nil, "\(item.name)")
            } else {
                #expect(throws: VoxClipError.self, "\(item.name)") { try ProjectJSON.decode(data) }
            }
        }
    }

    @Test func savingAfterDeletingTheOnlyNoteUsesTheCurrentBaseline() async throws {
        struct Replay: Decodable { let notes: [RecordingNote] }
        let fixture = try FixtureLoader.data("fixtures/projects/recording-notes.json")
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
        #expect(project.schemaVersion == 7)
        project.notes = try ProjectJSON.decoder().decode(Replay.self, from: fixture).notes
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("notes.voxclip")
        let store = JSONProjectStore(appVersion: "0.1.0")
        let withNote = try await store.saveSnapshot(project, to: url)
        #expect(try ProjectJSON.decode(withNote).schemaVersion == 9)
        project.notes.removeAll()
        let withoutNote = try await store.saveSnapshot(project, to: url)
        #expect(try ProjectJSON.decode(withoutNote).schemaVersion == 8)
    }

    @Test func projectOpenStopsRunningTurnsWithoutReplayingPendingEdits() async throws {
        let fixture = try FixtureLoader.data("fixtures/agent-chat/pending-turn.voxclip")
        var project = try ProjectJSON.decode(fixture)
        var running = try #require(project.agentThread?.turns.first)
        running.id = "t2"
        running.state = .running
        running.changes = []
        project.agentThread?.turns.append(running)
        let encoded = try ProjectJSON.encode(project)
        #expect(try ProjectJSON.encode(ProjectJSON.decode(encoded)) == encoded)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-thread-\(UUID().uuidString).voxclip")
        defer { try? FileManager.default.removeItem(at: url) }
        try encoded.write(to: url)
        let loaded = try await JSONProjectStore().load(from: url)
        #expect(loaded.agentThread?.turns.map(\.state) == [.pending, .stopped])
        #expect(loaded.agentThread?.turns[0].changes[0].state == .applied)
        #expect(loaded.captions == project.captions)
    }

    @Test func strictAgentWireRejectsUnknownKeysAndVersionMismatch() throws {
        let fixture = try FixtureLoader.data("fixtures/agent-chat/pending-turn.voxclip")
        let original = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        var invalid = original
        invalid["schemaVersion"] = 6
        #expect(throws: VoxClipError.self) { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: invalid)) }
        invalid = original
        invalid["agentThread"] = NSNull()
        #expect(throws: VoxClipError.self) { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: invalid)) }
        var thread = try #require(original["agentThread"] as? [String: Any])
        var turns = try #require(thread["turns"] as? [[String: Any]])
        var changes = try #require(turns[0]["changes"] as? [[String: Any]])
        var patches = try #require(changes[0]["patch"] as? [[String: Any]])
        patches[0]["unknown"] = true
        changes[0]["patch"] = patches
        turns[0]["changes"] = changes
        thread["turns"] = turns
        invalid["agentThread"] = thread
        #expect(throws: VoxClipError.self) { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: invalid)) }
    }

    @Test func spokenSourcesRequireV7AndV6ReaderRefusesThem() throws {
        let original = try ContextDemoProject.upgradeToV4(project())
        var document = try #require(JSONSerialization.jsonObject(with: ProjectJSON.encode(original)) as? [String: Any])
        document["schemaVersion"] = 6
        let legacy = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document))
        #expect(try ProjectJSON.decode(ProjectJSON.encode(legacy)).schemaVersion == 6)
        var media = try #require(document["media"] as? [String: Any])
        var companion = try #require(media["source"] as? [String: Any])
        let key = String(repeating: "b", count: 64)
        companion["contentKey"] = key
        companion.removeValue(forKey: "recordingHash")
        media["additionalSources"] = [companion]
        media["spokenSources"] = [["sourceKey": key, "offsetSeconds": 10_000,
                                  "wordIdPrefix": "r2.", "transcript": try #require(document["transcript"])]]
        document["media"] = media
        #expect(throws: (any Error).self) { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document)) }
        document["schemaVersion"] = 7
        let data = try JSONSerialization.data(withJSONObject: document)
        let raw = try ProjectJSON.decoder().decode(JSONValue.self, from: data)
        #expect(throws: VoxClipError.projectTooNew) { try ProjectMigrations.checkVersion(raw, maximumSupportedVersion: 6) }
        let spoken = try ProjectJSON.decode(data)
        #expect(try ProjectJSON.decode(ProjectJSON.encode(spoken)) == spoken)
    }

    struct V10Cases: Decodable, Sendable {
        struct Case: Decodable, Sendable { let name: String; let keep: [String]; let writes: Int }
        let project: String
        let version: Int
        let previous: Int
        let fields: [String: String]
        let cases: [Case]
        /// A file another producer wrote: a clip aim left with a mark's source time or shape (V9).
        struct Set: Decodable, Sendable { let project: String; let fields: [String: String]; let cases: [Case] }
        let noncanonical: Set
    }

    /// The v10 step (ADR-R61): picture marks read only at v10 and recording notes from v9, the writer picks the lowest version
    /// the kept fields need, and an older reader refuses v10 as too new.
    @Test func pictureMarksNeedV10AndOlderReadersRefuseIt() throws {
        func removing(_ keys: ArraySlice<String>, from value: Any) -> Any {
            guard let key = keys.first else { return value }
            if var array = value as? [Any], let index = Int(key) {
                if keys.count == 1 { array.remove(at: index) } else { array[index] = removing(keys.dropFirst(), from: array[index]) }
                return array
            }
            guard var object = value as? [String: Any] else { return value }
            if keys.count == 1 { object.removeValue(forKey: key) } else if let child = object[key] { object[key] = removing(keys.dropFirst(), from: child) }
            return object
        }
        let vectors = try JSONDecoder().decode(V10Cases.self, from: FixtureLoader.data("fixtures/agent-chat/v10-cases.json"))
        let sets = [V10Cases.Set(project: vectors.project, fields: vectors.fields, cases: vectors.cases), vectors.noncanonical]
        for set in sets {
            let golden = try FixtureLoader.data("fixtures/\(set.project)")
            for vector in set.cases {
                for version in [vectors.previous, vectors.version] {
                    var document: Any = try #require(JSONSerialization.jsonObject(with: golden) as? [String: Any])
                    for (name, pointer) in set.fields where !vector.keep.contains(name) {
                        document = removing(pointer.split(separator: "/").map(String.init)[...], from: document)
                    }
                    var root = try #require(document as? [String: Any])
                    root["schemaVersion"] = version
                    let data = try JSONSerialization.data(withJSONObject: root)
                    guard vector.writes <= version else {
                        #expect(throws: (any Error).self, "\(vector.name) read at v\(version)") { try ProjectJSON.decode(data) }
                        continue
                    }
                    let project = try ProjectJSON.decode(data)
                    let written = try ProjectJSON.encode(project)
                    #expect(try ProjectJSON.decode(written).schemaVersion == vector.writes, "\(vector.name) written from v\(version)")
                    #expect(try ProjectJSON.encode(ProjectJSON.decode(written)) == written, "\(vector.name) round-trips")
                }
            }
        }
        let raw = try ProjectJSON.decoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/\(vectors.project)"))
        #expect(throws: VoxClipError.projectTooNew) { try ProjectMigrations.checkVersion(raw, maximumSupportedVersion: vectors.previous) }
    }

    /// Malformed v10 version sets (#114 S7): both readers refuse each one, as the project schema does.
    @Test func malformedV10VersionSetsAreRefused() throws {
        func editing(_ value: Any, _ keys: ArraySlice<String>, _ newValue: Any?) -> Any {
            guard let key = keys.first else { return newValue ?? value }
            if var array = value as? [Any], let index = Int(key) {
                if keys.count == 1, newValue == nil { array.remove(at: index) } else { array[index] = editing(array[index], keys.dropFirst(), newValue) }
                return array
            }
            guard var object = value as? [String: Any] else { return value }
            if keys.count == 1 { object[key] = newValue } else if let child = object[key] { object[key] = editing(child, keys.dropFirst(), newValue) }
            return object
        }
        let vectors = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/agent-chat/v10-cases.json")) as? [String: Any])
        let malformed = try #require(vectors["malformed"] as? [String: Any])
        let golden = try FixtureLoader.data("fixtures/\(try #require(malformed["project"] as? String))")
        let cases = try #require(malformed["cases"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for vector in cases {
            var document: Any = try #require(JSONSerialization.jsonObject(with: golden) as? [String: Any])
            for pointer in vector["remove"] as? [String] ?? [] {
                document = editing(document, pointer.split(separator: "/").map(String.init)[...], nil)
            }
            for (pointer, value) in vector["set"] as? [String: Any] ?? [:] {
                document = editing(document, pointer.split(separator: "/").map(String.init)[...], value)
            }
            let data = try JSONSerialization.data(withJSONObject: document)
            #expect(throws: (any Error).self, "\(vector["name"] ?? "")") { try ProjectJSON.decode(data) }
        }
    }

    /// Review 2c, finding 9: the longest address is 2,048 Unicode scalars, ending in an emoji (2,049 UTF-16 units, fewer
    /// grapheme clusters); both readers and the schema count scalars, so a file one opens the other opens too.
    @Test func theLongestAddressCountsUnicodeScalars() throws {
        let vectors = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/agent-chat/v10-cases.json")) as? [String: Any])
        let longest = try #require(vectors["longestAddress"] as? [String: Any])
        let address = try #require(longest["value"] as? String)
        #expect(address.unicodeScalars.count == 2048 && address.utf16.count == 2049)
        let malformed = try #require(vectors["malformed"] as? [String: Any])
        let path = try #require(malformed["project"] as? String)
        var document = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/\(path)")) as? [String: Any])
        var thread = try #require(document["agentThread"] as? [String: Any])
        var turns = try #require(thread["turns"] as? [[String: Any]])
        var links = try #require(turns[0]["links"] as? [[String: Any]])
        links[1]["url"] = address
        turns[0]["links"] = links
        thread["turns"] = turns
        document["agentThread"] = thread
        let project = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document))
        #expect(project.agentThread?.turns[0].links?[1].url == address)
        let saved = try JSONProjectStore.decode(JSONProjectStore.encode(project))
        #expect(saved.agentThread?.turns[0].links?[1].url == address)
        // One scalar more is refused, as the malformed vectors say.
        links[1]["url"] = String(address.dropLast()) + "aa"
        turns[0]["links"] = links
        thread["turns"] = turns
        document["agentThread"] = thread
        #expect(throws: (any Error).self) { try ProjectJSON.decode(JSONSerialization.data(withJSONObject: document)) }
    }

    struct WriterVersionCase: Decodable, Sendable {
        let runtime: String?
        let writer: String
    }

    @Test func runtimeWriterVersionsSaveAndReload() async throws {
        let cases = try FixtureLoader.decode([WriterVersionCase].self, at: "fixtures/projects/writer-versions.json")
        let original = try project()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("writer.voxclip")
        for entry in cases {
            let store = JSONProjectStore(appVersion: entry.runtime)
            try await store.save(original, to: destination)
            let loaded = try await store.load(from: destination)
            #expect(loaded.savedBy.version == entry.writer)
            #expect(loaded.transcript == original.transcript)
            #expect(loaded.edits == original.edits)
        }
    }

    static var projectFixtureNames: [String] {
        guard let root = try? FixtureLoader.sharedRoot(), let files = try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("fixtures/projects"), includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "voxclip" }.map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }
    func temporaryDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../.build/mac-editing-tests/\(UUID().uuidString)").standardizedFileURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    func project(_ name: String = "interview-take") throws -> Project {
        try JSONProjectStore.decode(FixtureLoader.data("fixtures/projects/\(name).voxclip"))
    }
    @Test func storyPartsRoundTripInPlayOrder() throws {
        let base = try ContextDemoProject.upgradeToV4(project())
        var document = try #require(JSONSerialization.jsonObject(with: JSONProjectStore.encode(base)) as? [String: Any])
        var edits = try #require(document["edits"] as? [String: Any])
        document["schemaVersion"] = 4
        let legacy = try JSONProjectStore.decode(JSONSerialization.data(withJSONObject: document))
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(legacy)).schemaVersion == 4)
        edits["clips"] = [["id": "story", "startWordId": "w1", "endWordId": "w4", "title": NSNull(),
                           "origin": "manual", "aiResultId": NSNull(), "aiClipIndex": NSNull(), "selected": true,
                           "kind": "story", "parts": [["id": "closing", "startWordId": "w4", "endWordId": "w4"],
                                                         ["id": "opening", "startWordId": "w1", "endWordId": "w2"]]]]
        document["edits"] = edits
        document["schemaVersion"] = 5
        let story = try JSONProjectStore.decode(JSONSerialization.data(withJSONObject: document))
        #expect(story.edits.clips.count == 1)
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(story)) == story)
    }

    @Test func partCommandsKeepCutsAndWriteOnlyNecessaryVersions() throws {
        var project = try ContextDemoProject.upgradeToV4(project())
        let opening = ClipPart(id: "opening", startWordId: "w1", endWordId: "w2")
        let closing = ClipPart(id: "closing", startWordId: "w4", endWordId: "w4", reframe: .face(x: 0.3, y: 0.5))
        try project.applyEditing(.addClip(ClipRange(id: "story", startWordId: "w1", endWordId: "w4", parts: [closing, opening])))
        #expect(project.schemaVersion == 5)
        #expect(project.edits.clips.first?.playParts == [closing, opening])
        let cuts = project.edits.cutWordIds
        let before = project
        try project.applyEditing(.updateClip(id: "story", startIndex: 0, endIndex: 1))
        #expect(project == before)
        try project.applyEditing(.makeClipOfPart(clipId: "story", partId: "opening"))
        #expect(project.edits.clips.last?.playParts.first?.endWordId == "w2")
        try project.applyEditing(.setClipParts(id: "story", parts: [opening]))
        #expect(project.schemaVersion == 4)
        #expect(project.edits.cutWordIds == cuts)
    }

    @Test func timelineFieldsPromoteOnlyWhenWritten() throws {
        var story = try project()
        let opening = ClipPart(id: "opening", startWordId: "w1", endWordId: "w2")
        let closing = ClipPart(id: "closing", startWordId: "w4", endWordId: "w4")
        try story.applyEditing(.addClip(ClipRange(id: "story", startWordId: "w1", endWordId: "w4", parts: [opening, closing])))
        let original = try JSONProjectStore.encode(story)
        let untouched = try JSONProjectStore.decode(original)
        #expect(untouched.schemaVersion == 5)
        #expect(try JSONProjectStore.encode(untouched) == original)

        let title = ClipEffect(id: "timeline-title", clipId: "story", kind: .title, start: 0.3, end: 1, text: "Opening", position: .top)
        story = try ClipEffects.adding([title], to: story)
        let withTitle = try JSONProjectStore.encode(story)
        var document = try #require(JSONSerialization.jsonObject(with: withTitle) as? [String: Any])
        var effects = try #require(document["clipEffects"] as? [[String: Any]])
        effects[0]["fadeInSeconds"] = 0
        document["clipEffects"] = effects
        #expect(throws: VoxClipError.self) { try JSONProjectStore.decode(JSONSerialization.data(withJSONObject: document)) }
        document["schemaVersion"] = 6
        let edited = try JSONProjectStore.decode(JSONSerialization.data(withJSONObject: document))
        #expect(edited.schemaVersion == 6)
        #expect(edited.edits.clips == story.edits.clips)
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(edited)) == edited)
        let raw = try JSONDecoder().decode(JSONValue.self, from: JSONProjectStore.encode(edited))
        #expect(throws: VoxClipError.projectTooNew) { try ProjectMigrations.checkVersion(raw, maximumSupportedVersion: 5) }

        var faded = title
        faded.fadeInSeconds = 0
        let promoted = try ClipEffects.adding([faded], to: story)
        #expect(promoted == edited)
        story.clipEffects = [faded]
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(story)) == promoted)
        #expect(try ClipEffects.removing([faded.id], from: promoted).schemaVersion == 6)
    }
    @Test func fiveQuestionsRedesignFixture() throws {
        let fixture = try project("five-questions")
        #expect(fixture.title == "Five questions")
        #expect(fixture.edits.clips.filter(\.selected).count == 4)
        #expect(fixture.edits.clips.filter { !$0.selected && $0.origin == .ai }.count == 1)
        #expect(fixture.edits.cutWordIds.count == 8)
        #expect(try fixture.transcript?.words.filter { try isFillerText($0.text) }.count == 4)
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(fixture)) == fixture)
    }

    @Test(arguments: projectFixtureNames) func roundTrip(_ name: String) async throws {
        let original = try project(name)
        let data = try JSONProjectStore.encode(original)
        #expect(try JSONProjectStore.decode(data) == original)
        #expect(try JSONProjectStore.encode(original) == data)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(name + ".voxclip")
        let store = JSONProjectStore(appVersion: "9.8.7")
        try await store.save(original, to: url)
        let loaded = try await store.load(from: url)
        #expect(loaded.transcript == original.transcript)
        #expect(loaded.edits == original.edits)
        #expect(loaded.savedBy == ProjectWriter(version: "9.8.7"))
        #expect(loaded.modifiedAt != original.modifiedAt)
        #expect(loaded.media.source.relativePath == JSONProjectStore.relativePath(source: URL(fileURLWithPath: original.media.source.absolutePath), projectURL: url))
        let raw = try Data(contentsOf: url)
        #expect(raw.last == 10)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
        let output = directory.deletingLastPathComponent().appendingPathComponent("schema-outputs")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try raw.write(to: output.appendingPathComponent(name + ".voxclip"), options: .atomic)
    }

    @Test func invalidDocumentsAreRejectedStrictly() throws {
        let original = try project()
        let encoded = try JSONProjectStore.encode(original)
        let raw = try JSONDecoder().decode(JSONValue.self, from: encoded)
        guard case .object(let root) = raw else { Issue.record("Expected object"); return }
        func rejected(_ object: [String: JSONValue], error: VoxClipError? = nil) throws {
            let data = try JSONEncoder().encode(JSONValue.object(object))
            if let error { #expect(throws: error) { try JSONProjectStore.decode(data) } }
            else { #expect(throws: VoxClipError.self) { try JSONProjectStore.decode(data) } }
        }
        var changed = root; changed["unexpected"] = .bool(true); try rejected(changed)
        changed = root; changed["schemaVersion"] = .number(Double(ProjectMigrations.currentVersion + 1)); try rejected(changed, error: .projectTooNew)
        changed = root; changed["schemaVersion"] = .number(0); try rejected(changed)
        changed = root; changed["format"] = .string("another"); try rejected(changed)
        changed = root; changed["id"] = .string("not-uuid"); try rejected(changed)
        changed = root; changed["title"] = .null; try rejected(changed)
        changed = root; changed["createdAt"] = .string("2026-10-25T00:00:00+00:00"); try rejected(changed)
        for key in ["transcript", "media", "edits", "captions", "export", "share", "ai", "voiceLab", "savedBy"] {
            guard case .object(var object) = root[key] else { continue }
            object["unknown"] = .bool(true)
            changed = root; changed[key] = .object(object); try rejected(changed)
            object.removeValue(forKey: "unknown")
            if let first = object.keys.sorted().first { object.removeValue(forKey: first) }
            changed = root; changed[key] = .object(object); try rejected(changed)
        }
        var invalid = original
        invalid.transcript!.words[0].end = invalid.transcript!.words[0].start
        #expect(throws: VoxClipError.self) { try JSONProjectStore.encode(invalid) }
        invalid = original; invalid.edits.pauseKeepSeconds = 2
        #expect(throws: VoxClipError.self) { try JSONProjectStore.encode(invalid) }
        invalid = original; invalid.transcript!.words[0].conf = 1.1
        #expect(throws: VoxClipError.self) { try JSONProjectStore.encode(invalid) }
        invalid = original; invalid.transcript!.words[0].text = "o\u{303}"
        #expect(throws: VoxClipError.self) { try JSONProjectStore.encode(invalid) }
    }

    @Test func referenceCleanupAndProjectOperations() throws {
        var original = try project("clip-from-long-take")
        original.edits.cutWordIds.append("missing")
        original.edits.cutPauseIds.append("pause-after-missing")
        original.edits.corrections["missing"] = "text"
        let word = original.transcript!.words[0]
        original.edits.corrections[word.id] = word.text
        original.edits.clips.append(ClipRange(id: "invalid", startWordId: "missing", endWordId: word.id))
        original.edits.clips[0].aiResultId = "missing"
        original.edits.activeClipId = "invalid"
        original.share.captions["invalid"] = "drop"
        original.extensions = ["test.extension": .object(["kept": .number(1)])]
        let cleaned = JSONProjectStore.cleanReferences(original)
        let raw = try ProjectJSON.encode(original)
        let (decoded, warnings) = try JSONProjectStore.decodeReportingWarnings(raw)
        #expect(decoded == cleaned.project)
        #expect(warnings == cleaned.warnings)
        #expect(try JSONProjectStore.decode(raw) == cleaned.project)
        #expect(try ProjectJSON.decode(JSONProjectStore.encode(original)) == cleaned.project)
        #expect(cleaned.warnings.count == 7)
        #expect(!cleaned.project.edits.cutWordIds.contains("missing"))
        #expect(cleaned.project.edits.activeClipId == nil)
        #expect(cleaned.project.edits.clips[0].aiResultId == nil)
        #expect(cleaned.project.edits.clips[0].aiClipIndex == nil)
        #expect(cleaned.project.extensions == original.extensions)
        var project = cleaned.project
        let id = project.edits.clips[0].id
        project.share.captions[id] = "to remove"
        try project.applyEditing(.removeClip(id: id))
        #expect(project.share.captions[id] == nil && !project.ai.results.isEmpty)
        let transcript = project.transcript!
        project.edits.pauseKeepSeconds = 0.42
        project.replaceTranscript(transcript)
        #expect(project.edits.cutWordIds.isEmpty && project.edits.corrections.isEmpty && project.edits.clips.isEmpty)
        #expect(project.share.captions.isEmpty && project.ai.results.isEmpty && project.edits.pauseThresholdSeconds == 0.8)
        #expect(project.edits.pauseKeepSeconds == 0.42)
        var unrefined = transcript
        unrefined.refined = false
        project.replaceTranscript(unrefined)
        #expect(project.edits.pauseThresholdSeconds == 1 && project.edits.pauseKeepSeconds == 0.42)
    }

    @Test func sourceResolutionChecksSizeAndHashAndRelativeFallback() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.bin"), wrong = directory.appendingPathComponent("wrong.bin")
        try Data([1, 2, 3, 4]).write(to: source)
        try Data([4, 3, 2, 1]).write(to: wrong)
        var project = try project()
        project.media.source.absolutePath = wrong.path
        project.media.source.relativePath = "source.bin"
        project.media.source.sizeBytes = 4
        project.media.source.contentKey = try JSONProjectStore.contentKey(for: source)
        let store = JSONProjectStore(appVersion: "9.8.7"), projectURL = directory.appendingPathComponent("test.voxclip")
        let snapshot = project
        let interrupted = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.resolveSource(for: snapshot, projectURL: projectURL)
        }
        await #expect(throws: CancellationError.self) { try await interrupted.value }
        #expect(try await store.resolveSource(for: project, projectURL: projectURL) == source)
        try await store.save(project, to: projectURL)
        #expect(try await store.load(from: projectURL).media.source.absolutePath == source.path)
        project.media.source.relativePath = "wrong.bin"
        await #expect(throws: VoxClipError.self) { try await store.resolveSource(for: project, projectURL: projectURL) }
        project.media.source.absolutePath = source.path
        #expect(try await store.resolveSource(for: project, projectURL: projectURL) == source)
        #expect(JSONProjectStore.relativePath(source: source, projectURL: directory.appendingPathComponent("child/test.voxclip")) == "../source.bin")
    }

    @Test func failedProjectSavePreservesExistingBytes() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("test.voxclip")
        let existing = Data("previous document".utf8)
        try existing.write(to: destination)
        var invalid = try project(); invalid.media.source.durationSeconds = -.infinity
        await #expect(throws: (any Error).self) { try await JSONProjectStore(appVersion: "9.8.7").save(invalid, to: destination) }
        #expect(try Data(contentsOf: destination) == existing)
    }

    @Test func relinkingDifferentMediaRequiresConfirmationAndDurationTolerance() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.bin")
        try Data([1, 2, 3]).write(to: source)
        var original = try project()
        original.notes = [.init(id: "note-opening", recordingKey: original.media.source.contentKey, seconds: 0, text: "Use the opening.", spoken: false, createdAt: original.createdAt)]
        let store = JSONProjectStore(appVersion: "9.8.7")
        let probe = MediaProbeResult(durationSeconds: original.media.source.durationSeconds + 0.04, isPlayable: true)
        await #expect(throws: VoxClipError.self) { try await store.relink(original, to: source, probe: probe) }
        let linked = try await store.relink(original, to: source, probe: probe, confirmedDifferent: true)
        #expect(linked.media.source.sizeBytes == 3 && linked.media.source.absolutePath == source.path)
        #expect(linked.transcript == original.transcript && linked.edits == original.edits)
        #expect(linked.media.source.durationSeconds == original.media.source.durationSeconds)
        #expect(linked.notes.first?.recordingKey == linked.media.source.contentKey)
        let wrongDuration = MediaProbeResult(durationSeconds: original.media.source.durationSeconds + 0.06, isPlayable: true)
        await #expect(throws: VoxClipError.self) { try await store.relink(original, to: source, probe: wrongDuration, confirmedDifferent: true) }
        #expect(try await store.relink(linked, to: source, probe: wrongDuration) == linked)
    }

    @Test func orderedCutIDsAndCorrectionsRetainNumbers() throws {
        var project = try project("clip-from-long-take")
        let ids = project.transcript!.words.map(\.id)
        project.edits.cutWordIds = [ids[10], ids[1]]
        project.edits.corrections = [ids[10]: "line\ntext", ids[1]: "brace } and quote \""]
        project.captions.overrides["corrections"] = .object(["do-not-touch": .bool(true)])
        project.media.source.sizeBytes = 9_007_199_254_740_993
        let encoded = try JSONProjectStore.encode(project), decoded = try JSONProjectStore.decode(encoded)
        #expect(decoded.media.source.sizeBytes == project.media.source.sizeBytes)
        #expect(decoded.edits.cutWordIds == [ids[1], ids[10]])
        #expect(decoded.edits.corrections == project.edits.corrections)
        #expect(decoded.captions.overrides == project.captions.overrides)
        let text = String(decoding: encoded, as: UTF8.self)
        let first = try #require(text.range(of: "\"\(ids[1])\" : \"brace")), last = try #require(text.range(of: "\"\(ids[10])\" : \"line"))
        #expect(first.lowerBound < last.lowerBound)
    }

    @Test func settingsDebounceAndFlushPreserveUnknownKeysAndModels() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": directory.path])
        let timer = SettingsDebounceClock()
        let store = JSONSettingsStore(locations: locations, debounceSleep: { try await timer.sleep() })
        func poll(_ condition: () async -> Bool) async throws -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            while !(await condition()) {
                if clock.now >= deadline { return false }
                try await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
        var settings = try await store.load()
        #expect(settings["editing.pauseBreath"] == .string("natural"))
        settings.values["future.setting"] = .object(["keep": .bool(true)])
        settings.setModelID("claude", for: "anthropic")
        settings.setModelID("gpt", for: "openai")
        try await store.save(settings)
        #expect(!FileManager.default.fileExists(atPath: locations.settings.path))
        #expect(try await poll { await timer.scheduled == 1 })
        settings.values["general.appearance"] = .string("dark")
        try await store.save(settings)
        #expect(try await poll { await timer.scheduled == 2 })
        await timer.advance(0)
        #expect(try await poll { await timer.finished.contains(0) })
        #expect(!FileManager.default.fileExists(atPath: locations.settings.path))
        await timer.advance(1)
        #expect(try await poll { FileManager.default.fileExists(atPath: locations.settings.path) })
        #expect(FileManager.default.fileExists(atPath: locations.settings.path))
        let disk = try JSONDecoder().decode(SettingsDocument.self, from: Data(contentsOf: locations.settings))
        #expect(disk.modelID(for: "anthropic") == "claude" && disk.modelID(for: "openai") == "gpt")
        #expect(disk["general.appearance"] == .string("dark"))
        try await store.save(SettingsDocument(values: ["cache.limitGB": .number(10)]))
        #expect(try await poll { await timer.scheduled == 3 })
        try await store.flush()
        await timer.advance(2)
        let loaded = try await JSONSettingsStore(locations: locations).load()
        #expect(loaded.values["future.setting"] == disk.values["future.setting"])
        #expect(loaded["cache.limitGB"] == .number(10))
        #expect(loaded["general.appearance"] == .string("system"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["settings.json"])
        let outputs = directory.deletingLastPathComponent().appendingPathComponent("schema-outputs")
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        try Data(contentsOf: locations.settings).write(to: outputs.appendingPathComponent("settings.json"), options: .atomic)
    }

    @Test func settingsInvalidAndFailedWritesLeaveOldFile() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": directory.path])
        let store = JSONSettingsStore(locations: locations)
        try await store.save(SettingsDocument(values: ["cache.limitGB": .number(5)])); try await store.flush()
        let existing = try Data(contentsOf: locations.settings)
        for settings in [SettingsDocument(schema: "future"), SettingsDocument(values: ["cache.limitGB": .number(3)]),
                         SettingsDocument(values: ["llm.model.openai": .string("")]), SettingsDocument(values: ["update.autoCheck": .number(1)])] {
            await #expect(throws: VoxClipError.self) { try await store.save(settings) }
        }
        #expect(try Data(contentsOf: locations.settings) == existing)
        let blocker = directory.appendingPathComponent("blocker")
        try existing.write(to: blocker)
        let blocked = JSONSettingsStore(locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": blocker.path]))
        try await blocked.save(SettingsDocument())
        await #expect(throws: (any Error).self) { try await blocked.flush() }
        #expect(try Data(contentsOf: blocker) == existing)
    }

    @Test func cacheEvictsLRUButProtectsOpenEntriesAndModels() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": directory.path])
        let store = CacheStore(locations: locations)
        let keys = [String(repeating: "a", count: 64), String(repeating: "b", count: 64), String(repeating: "c", count: 64)]
        for (index, key) in keys.enumerated() {
            let entry = CacheEntry(contentKey: key, createdAt: Date(timeIntervalSince1970: 0), lastAccessAt: Date(timeIntervalSince1970: Double(index)), bytes: 1000)
            try await store.record(entry)
        }
        try FileManager.default.createDirectory(at: locations.models, withIntermediateDirectories: true)
        let model = locations.models.appendingPathComponent("model.bin")
        try Data([1]).write(to: model)
        try await store.evict(limitBytes: 2000, protectedKeys: [keys[0]])
        #expect(FileManager.default.fileExists(atPath: locations.cache.appendingPathComponent(keys[0]).path))
        #expect(!FileManager.default.fileExists(atPath: locations.cache.appendingPathComponent(keys[1]).path))
        #expect(FileManager.default.fileExists(atPath: locations.cache.appendingPathComponent(keys[2]).path))
        #expect(try await store.entry(contentKey: "../Models") == nil)
        #expect(try await store.entry(contentKey: keys[2]) != nil)
        try await store.evict(limitBytes: 0, protectedKeys: [keys[0]])
        #expect(FileManager.default.fileExists(atPath: locations.cache.appendingPathComponent(keys[0]).path))
        #expect(FileManager.default.fileExists(atPath: model.path))
    }

    @Test func cacheCorruptionIsAMissAndSymlinksAreNotEvicted() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": directory.path])
        let store = CacheStore(locations: locations)
        let key = String(repeating: "d", count: 64), symbolicKey = String(repeating: "e", count: 64)
        let entry = locations.cache.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: entry.appendingPathComponent("meta.json"))
        #expect(try await store.entry(contentKey: key) == nil)
        try FileManager.default.createDirectory(at: locations.models, withIntermediateDirectories: true)
        let model = locations.models.appendingPathComponent("model.bin")
        try Data([1, 2, 3]).write(to: model)
        try FileManager.default.createSymbolicLink(at: locations.cache.appendingPathComponent(symbolicKey), withDestinationURL: locations.models)
        try await store.evict(limitBytes: 0, protectedKeys: [])
        #expect(!FileManager.default.fileExists(atPath: entry.path))
        #expect(try Data(contentsOf: model) == Data([1, 2, 3]))
        #expect(try await store.entry(contentKey: symbolicKey) == nil)
    }

    @Test(arguments: [false, true]) func pruningKeepsReferencedResultsAndNewestTen(referencedIsOld: Bool) async throws {
        var project = try project("clip-from-long-take")
        project.ai.results[0].createdAt = Date(timeIntervalSince1970: referencedIsOld ? -1 : 20)
        let referenced = project.ai.results[0]
        for index in 0..<14 {
            var result = referenced
            result.id = "result-\(index)"
            result.createdAt = Date(timeIntervalSince1970: Double(index / 2))
            project.ai.results.append(result)
        }
        let first = referencedIsOld ? 4 : 5
        let expectedIDs = [referenced.id] + (first..<14).map { "result-\($0)" }
        let encoded = try JSONProjectStore.encode(project)
        #expect(try ProjectJSON.decode(encoded).ai.results.map(\.id) == expectedIDs)
        #expect(try JSONProjectStore.decode(encoded).ai.results.map(\.id) == expectedIDs)
        #expect(JSONProjectStore.pruneAIResults(project).ai.results.map(\.id) == expectedIDs)
        #expect(project.ai.results.count == 15)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("retained.voxclip"), store = JSONProjectStore(appVersion: "9.8.7")
        try await store.save(project, to: url)
        let loaded = try await store.load(from: url)
        #expect(loaded.ai.results.map(\.id) == expectedIDs)
    }

    @Test func loadWarningsAreLoggedAndReturnedPerDocument() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var first = try project(), second = try project()
        first.edits.cutWordIds.append("missing-word")
        second.edits.cutPauseIds += ["pause-after-missing-one", "pause-after-missing-two"]
        let firstURL = directory.appendingPathComponent("first.voxclip"), secondURL = directory.appendingPathComponent("second.voxclip")
        try ProjectJSON.encode(first).write(to: firstURL)
        try ProjectJSON.encode(second).write(to: secondURL)
        let logger = EditingTestLogger(), store = JSONProjectStore(logger: logger)
        async let firstResult = store.loadReportingWarnings(from: firstURL)
        async let secondResult = store.loadReportingWarnings(from: secondURL)
        let (firstReport, secondReport) = try await (firstResult, secondResult)
        #expect(firstReport.1 == ["Dropped 1 invalid cut word reference(s)"])
        #expect(secondReport.1 == ["Dropped 2 invalid cut pause reference(s)"])
        #expect(!firstReport.0.edits.cutWordIds.contains("missing-word"))
        #expect(!secondReport.0.edits.cutPauseIds.contains("pause-after-missing-one"))
        _ = try await store.load(from: firstURL)
        let entries = await logger.entries
        #expect(entries.count == 3)
        #expect(entries.allSatisfy { $0.level == .warn && $0.category == "import" })
        #expect(entries.filter { $0.message == firstReport.1[0] }.count == 2)
        #expect(entries.filter { $0.message == secondReport.1[0] }.count == 1)
    }
}

actor EditingTestLogger: Logger {
    private(set) var entries: [LogEntry] = []
    func write(_ entry: LogEntry) async {
        entries.append(entry)
        await Task.yield()
    }
}
