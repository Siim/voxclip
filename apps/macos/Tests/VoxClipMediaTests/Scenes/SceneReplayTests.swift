@preconcurrency import AVFoundation
import CoreMedia
import CoreGraphics
import CryptoKit
import Foundation
import PersonMaskTestSupport
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import voxclip_cli

/// Where the replay can run: a session with a window server, as the scene tests need, and a data folder of its own.
enum SceneReplayHost {
    static let canDrawPages = CGSessionCopyCurrentDictionary() != nil || ProcessInfo.processInfo.environment["VOXCLIP_REQUIRE_SCENE_PAGES"] == "1"
    static let hasDataFolder = !(ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] ?? "").isEmpty
}

/// Scene plan package 5, step 6: one directing run from the first message to the last answer, through the connection real
/// directing runs use. A scripted Claude Code (`replays/fake-claude-scenes.py`) calls the chat's MCP server: the guide, where
/// the person is, a page with two mistakes, the report, the page corrected and laid out over the body, a look, an edit, a
/// second look, the music's facts, its drop on a word, and the answer. Everything VoxClip does is real: the checker, the
/// finished picture, the person, the track's facts and the placer. The script writes down every byte VoxClip sent it, so
/// the test can say what a directing run sends and that nothing is sent twice.
///
/// The recording is made from an approved generated photo (shared/fixtures/person-mask), never footage.
@Suite(.serialized, .offlineFixtures,
       .enabled(if: SceneReplayHost.canDrawPages, "draws pages: needs a login session with a window server (not a plain ssh session)"),
       .enabled(if: SceneReplayHost.hasDataFolder, "writes pages and a track: needs VOXCLIP_DATA_DIR"),
       .timeLimit(.minutes(30)))
@MainActor struct SceneReplayTests {
    struct Session: Decodable {
        struct Page: Decodable { let beats: [JSONValue] }
        struct Music: Decodable { let wordId: String; let trackSeconds: Double }
        let clipId: String
        let message: String
        let words: [String]
        let wordSeconds: Double
        let looks: [[Double]]
        let edit: JSONValue
        let music: Music
        let result: JSONValue
    }

    /// 6 s of the person in `long-hair.jpg` at 1080 × 1920 with a click track under it as its sound.
    struct Stage: Error, CustomStringConvertible { let name: String; let error: any Error; var description: String { "\(name): \(error)" } }

    /// `work`, its error named by `stage`.
    static func stage<Value>(_ name: String, _ work: () async throws -> Value) async throws -> Value {
        do { return try await work() } catch { throw Stage(name: name, error: error) }
    }

    static func recording(in folder: URL) async throws -> URL {
        let photo = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/person-mask/long-hair.jpg")
        let cutout = try await stage("cutout") { try await TestScene.cutout(photo: photo) }
        let video = folder.appendingPathComponent("person.mov"), sound = folder.appendingPathComponent("sound.m4a")
        _ = try await stage("video") {
            try await TestVideo.write(TestScene.single(cutout, size: CGSize(width: 1080, height: 1920)), options: TestVideo.Options(duration: 6), to: video)
        }
        try await stage("sound") { try SyntheticFiles.write(SyntheticTracks.click(bpm: 100, seconds: 6), to: sound, format: .aac) }
        let composition = AVMutableComposition()
        // The assets stay alive until the export: a track of a released asset can't be inserted.
        let pictureAsset = AVURLAsset(url: video), soundAsset = AVURLAsset(url: sound)
        let sourceVideo = try #require(try await stage("video track") { try await pictureAsset.loadTracks(withMediaType: .video).first })
        let sourceAudio = try #require(try await stage("sound track") { try await soundAsset.loadTracks(withMediaType: .audio).first })
        let range = try await sourceVideo.load(.timeRange), heard = try await sourceAudio.load(.timeRange)
        let track = try #require(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        try await stage("insert video") { try track.insertTimeRange(range, of: sourceVideo, at: .zero) }
        let audio = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        // From where the sound starts: an AAC track begins after its priming, not at zero.
        try await stage("insert sound") {
            try audio.insertTimeRange(CMTimeRange(start: heard.start, duration: min(range.duration, heard.duration)), of: sourceAudio, at: .zero)
        }
        let output = folder.appendingPathComponent("take.mp4")
        let session = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await stage("mux") { try await session.export(to: output, as: .mp4) }
        withExtendedLifetime((pictureAsset, soundAsset)) {}
        return output
    }

    /// The take as a saved project: the replay's words over the recording, one clip over all of them in 9:16 with captions,
    /// and a track whose drop is at 10 s under the clip.
    static func project(_ replay: Session, in folder: URL, data: URL) async throws -> URL {
        let source = try await recording(in: folder)
        let words = replay.words.enumerated().map { index, text in
            TimedWord(id: "w\(index + 1)", text: text, start: Double(index) * replay.wordSeconds, end: Double(index + 1) * replay.wordSeconds)
        }
        let transcript = Transcript(words: words, durationSeconds: Double(words.count) * replay.wordSeconds,
                                    engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
                                    rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
        let probe = try await stage("probe") { try await AVMediaProbe().probe(source) }
        let size = try #require((try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value)
        var project = Project(id: UUID().uuidString.lowercased(), createdAt: Date(), modifiedAt: Date(), savedBy: ProjectWriter(version: "9.8.7"),
            media: ProjectMedia(source: MediaReference(absolutePath: source.path, sizeBytes: size, durationSeconds: probe.durationSeconds,
                contentKey: try JSONProjectStore.contentKey(for: source), video: probe.video, audio: probe.audio)),
            transcript: transcript,
            edits: ProjectEdits(clips: [ClipRange(id: replay.clipId, startWordId: "w1", endWordId: "w\(words.count)", title: "Replay")],
                                activeClipId: replay.clipId))
        project = try ContextDemoProject.upgradeToV4(project)
        project.clipControls = [ProjectClipControls(clipId: replay.clipId, shape: .portrait)]
        project.captions.styleId = "vox-bold"
        let file = "\(project.id)/music-replay-drop.wav"
        let track = MusicRenderInput.root(dataRoot: data).appendingPathComponent(file)
        try FileManager.default.createDirectory(at: track.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await stage("drop") { try SyntheticFiles.write(SyntheticTracks.drop(), to: track, format: .wav16) }
        let digest = SHA256.hash(data: try Data(contentsOf: track)).map { String(format: "%02x", $0) }.joined()
        let music = ProjectMusic(id: "music-replay", clipId: replay.clipId, asset: MusicAsset(file: file, sha256: digest, durationSeconds: 32),
                                 source: .file, title: "Replay drop", license: .own, gainDb: -18, ducking: true, startOffsetSeconds: 0)
        project = try MusicProject.setting(music, clipId: replay.clipId, in: project)
        let url = folder.appendingPathComponent("Replay.voxclip")
        try await stage("save") { try await JSONProjectStore(appVersion: "9.8.7").save(project, to: url) }
        return url
    }

    /// Every string of `value` at least `bytes` long, wherever it is.
    static func strings(_ value: JSONValue, atLeast bytes: Int) -> [String] {
        switch value {
        case .string(let text): text.utf8.count >= bytes ? [text] : []
        case .array(let items): items.flatMap { strings($0, atLeast: bytes) }
        case .object(let fields): fields.values.flatMap { strings($0, atLeast: bytes) }
        default: []
        }
    }

    @Test func aDirectingRunFromTheFirstMessageToTheAnswerSendsEachThingOnce() async throws {
        let shared = try SharedResources.locate()
        let replays = shared.root.appendingPathComponent("fixtures/agent-chat/replays")
        let replay = try JSONDecoder().decode(Session.self, from: Data(contentsOf: replays.appendingPathComponent("scene-session/session.json")))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vx-scene-replay-\(UUID().uuidString)", isDirectory: true)
        let log = folder.appendingPathComponent("sent", isDirectory: true), home = folder.appendingPathComponent("home", isDirectory: true)
        for directory in [log, home] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        let locations = DataLocations()
        let url = try await Self.project(replay, in: folder, data: locations.root)
        let project = try JSONProjectStore.decode(Data(contentsOf: url))

        let connector = CLIConnector(id: .claudeCode, catalog: LLMCatalog(document: try FixtureLoader.decode(JSONValue.self, at: "catalog/llm-providers.json")),
                                     log: RedactingLogger(homeDirectory: home.path), executable: replays.appendingPathComponent("fake-claude-scenes.py"),
                                     environment: ["PATH": "/usr/bin:/bin", "HOME": home.path, "TMPDIR": folder.path, "VOXCLIP_SCENE_REPLAY_LOG": log.path],
                                     temporaryDirectory: folder, loginShellPATH: "/usr/bin:/bin")
        // The clip's drawn graphics are kept in a folder of the replay's own, emptied when the edit's row appears: the second
        // look draws right after an edit with nothing kept, the case the finished picture once got wrong.
        let cache = Mutex(folder.appendingPathComponent("cache-1", isDirectory: true))
        let render: @Sendable (Project, String) async throws -> RenderRequest = { project, clipID in
            var request = try await HarnessProject.finishedRender(project, clipID: clipID, projectURL: url)
            if let scene = request.scene {
                request.scene = SceneRenderInput(sceneId: scene.sceneId, asset: scene.asset, folder: scene.folder, cache: cache.withLock { $0 },
                                                 layers: scene.layers, shape: scene.shape, beats: scene.beats, groups: scene.groups, fps: scene.fps,
                                                 frameCount: scene.frameCount, width: scene.width, height: scene.height, captions: scene.captions)
                request.scene?.problem = scene.problem
            }
            return request
        }
        try await AgentScenes.$override.withValue(true) {
            let session = try AgentChatSession(project: project, shared: shared, connector: connector, model: "default", projectURL: url,
                finishedFrames: { project, clipID, times in
                    try await HarnessFinishedFrames.draw(try await render(project, clipID), project: project, projectURL: url, times: times)
                },
                sceneHost: SceneToolHost.make(locations: locations, shared: shared, projectURL: url, render: render))
            session.context = .init(clipID: replay.clipId)
            var emptied = false
            session.onChange = { [weak session] in
                guard !emptied, (session?.project.agentThread?.turns.last?.changes.count ?? 0) >= 2 else { return }
                emptied = true
                cache.withLock { $0 = folder.appendingPathComponent("cache-2", isDirectory: true) }
            }
            await session.send(.init(text: replay.message))
            if case .approvalRequired(let approval) = session.status { await session.respond(to: approval, allow: true) }
            await session.waitUntilIdle()
            if let failure = try? String(contentsOf: log.appendingPathComponent("failure.txt"), encoding: .utf8) {
                Issue.record("The script stopped: \(failure)")
            }
            if let keep = ProcessInfo.processInfo.environment["VOXCLIP_SCENE_REPLAY_KEEP"], !keep.isEmpty {
                try? FileManager.default.removeItem(atPath: keep)
                try FileManager.default.copyItem(at: log, to: URL(fileURLWithPath: keep, isDirectory: true))
            }

            // The run, as the chat shows it: the steps in order, the refused page, and one row a page, edit and moment.
            #expect(session.status == .finished, "\(session.status)")
            #expect(emptied, "the second look came right after the edit, with nothing kept")
            let turn = try #require(session.project.agentThread?.turns.last)
            #expect(turn.summary == replay.result[ai: "say"].aiString)
            #expect(turn.steps.map(\.tool) == ["scene_guide", "read_scene", "write_scene", "write_scene", "read_frames", "edit_scene",
                                               "read_frames", "music_facts", "place_music_moment"])
            #expect(turn.steps.map(\.ok) == [true, true, false, true, true, true, true, true, true])
            #expect(turn.changes.map(\.label) == ["Graphics: 2 moments", "Graphics: 2 moments", "Music: on \u{201C}two\u{201D}"])
            #expect(turn.changes.allSatisfy { $0.clipId == replay.clipId && $0.review == .applied })
            let scene = try #require(ProjectScenes.scene(of: replay.clipId, in: session.project))
            #expect(scene.variants["9:16"]?[ai: "colors"][ai: "accent"] == replay.edit[ai: "value"])
            let music = try #require(MusicProject.entry(for: replay.clipId, in: session.project))
            let word = try #require(project.transcript?.words.first { $0.id == replay.music.wordId })
            #expect(abs(music.startOffsetSeconds - (replay.music.trackSeconds - word.start)) < 0.01, "\(music)")

            // What VoxClip sent Claude Code: the prompt once, then each answer once.
            let prompt = try Data(contentsOf: log.appendingPathComponent("prompt.txt"))
            let system = try String(contentsOf: log.appendingPathComponent("system.txt"), encoding: .utf8)
            let calls = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: log.appendingPathComponent("calls.json"))).aiArray
            let files = try FileManager.default.contentsOfDirectory(atPath: log.path).filter { $0.hasSuffix(".json") && !$0.hasSuffix(".sent.json") }
                .filter { $0.first?.isNumber == true }.sorted()
            var texts: [String] = [], pictures: [String] = []
            for file in files {
                let reply = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: log.appendingPathComponent(file)))
                for part in reply[ai: "result"][ai: "content"].aiArray {
                    if part[ai: "type"].aiString == "image" { pictures.append(part[ai: "data"].aiString ?? "") }
                    guard let text = part[ai: "text"].aiString else { continue }
                    let value = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
                    texts += Self.strings(value, atLeast: 256)
                }
            }
            let guide = try SceneGuide.text(shared: shared)
            #expect(texts.filter { $0 == guide }.count == 1, "the guide once, in its own answer")
            #expect(!String(decoding: prompt, as: UTF8.self).contains(guide.prefix(400)) && !system.contains(guide.prefix(400)), "the guide only when asked")
            #expect(Set(texts).count == texts.count, "a long text sent twice: \(texts.filter { text in texts.filter { $0 == text }.count > 1 }.map { $0.prefix(80) })")
            // Each picture once; the second look's, at the first look's times, show the edit.
            #expect(pictures.count == replay.looks.map(\.count).reduce(0, +) && Set(pictures).count == pictures.count, "each picture once")
            for text in texts { #expect(!String(decoding: prompt, as: UTF8.self).contains(text), "the prompt holds an answer") }

            // The page follows the guide's rules 4 and 9: its beats hide the captions, and its number, laid out in the room
            // that frees under the chin, is at least a sixth of the width high, so no answer says it is small.
            let layout = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: log.appendingPathComponent("layout.json")))
            #expect((layout[ai: "number"].aiInt ?? 0) >= 180, "\(layout)")
            #expect(scene.captions == .hidden)
            for file in files {
                #expect(!(try String(contentsOf: log.appendingPathComponent(file), encoding: .utf8)).contains("small on a phone"), "\(file)")
            }

            // The sizes a directing run sends (the report of step 6).
            func bytes(_ tool: String, _ key: String, _ index: Int = 0) -> Int {
                let matching = tool.isEmpty ? calls.filter { $0[ai: "method"].aiString == "tools/list" } : calls.filter { $0[ai: "tool"].aiString == tool }
                return matching.dropFirst(index).first?[ai: key].aiInt ?? -1
            }
            print("Scene replay sizes: system prompt \(system.utf8.count) B; prompt \(prompt.count) B; tool list \(bytes("", "received")) B; guide answer \(bytes("scene_guide", "received")) B; read_scene \(bytes("read_scene", "received")) B; "
                  + "page call \(bytes("write_scene", "sent", 1)) B, its answer \(bytes("write_scene", "received", 1)) B; report \(bytes("write_scene", "received")) B; "
                  + "look of \(replay.looks[0].count) \(bytes("read_frames", "received")) B, of \(replay.looks[1].count) \(bytes("read_frames", "received", 1)) B; "
                  + "edit call \(bytes("edit_scene", "sent")) B; music facts \(bytes("music_facts", "received")) B; moment \(bytes("place_music_moment", "received")) B; "
                  + "all answers \(calls.compactMap { $0[ai: "received"].aiInt }.reduce(0, +)) B, all calls \(calls.compactMap { $0[ai: "sent"].aiInt }.reduce(0, +)) B")
        }
    }
}
