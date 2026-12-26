@preconcurrency import AVFoundation
import CoreImage
import Foundation
import ImageIO
import PersonMaskTestSupport
import Synchronization
import Testing
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipMedia
import VoxClipSceneClient

/// The command line's scenes (scene plan 4b, step 6): `voxclip-cli scene add|check|remove`, an export through the
/// command line that draws the scene, FCPXML, subtitles and other shapes that leave it out and say so, and `check`'s line
/// for a scene that can't be drawn. The recording is made from an approved generated photo
/// (shared/fixtures/person-mask), never footage; the page is shared/fixtures/scenes/pages/story.
///
/// The project is the v11 golden project's words (w1…w15, 0.5 s each, 8 s) on that recording, with two cuts (w6 and
/// w13) and a corrected word (w14). Its graphics: big words behind the head over w2…w4 (0.2 s before, 0.3 s after) and a
/// chart in front over w9…w12 (0.5 s after). With w6 cut, the chart comes 0.5 s earlier: frames 105 to 179.
///
/// Set VOXCLIP_SCENE_PROOF_DIR to keep the exported video and eight frames of it as PNG there.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(30)))
struct SceneCLITests {
    static let size = (width: 1080, height: 1920)
    /// The words' frames and the chart's, at 30 fps, after the cuts.
    static let wordsFrames = 9..<69, chartFrames = 105..<180

    struct Run: CustomStringConvertible {
        let status: Int32, stdout: String, stderr: String
        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(stdout.utf8))) as? [String: Any]
                ?? stdout.split(separator: "\n").last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        }
        var description: String { "exit \(status)\nstdout: \(stdout.prefix(3000))\nstderr: \(stderr.prefix(3000))" }
    }

    /// Runs the command line built beside the helper, with its own data folder (`folder/data`) and scratch, no keys and
    /// no keychain. Stops it by its own number after `timeout` seconds.
    static func cli(_ arguments: [String], in folder: URL, timeout: Double = 900, started: (@Sendable (Int32) -> Void)? = nil) async throws -> Run {
        let executable = try SceneHelper.locate().deletingLastPathComponent().appendingPathComponent("voxclip-cli")
        let fm = FileManager.default
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasSuffix("_API_KEY") { environment.removeValue(forKey: key) }
        environment["VOXCLIP_NO_KEYCHAIN"] = "1"
        environment["VOXCLIP_LIVE_TESTS"] = "0"
        environment["VOXCLIP_TEST_DOWNLOAD"] = "0"
        environment["VOXCLIP_DATA_DIR"] = folder.appendingPathComponent("data", isDirectory: true).path
        environment["VOXCLIP_SHARED_DIR"] = ScenesFixture.shared.path
        let scratch = folder.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        environment["TMPDIR"] = scratch.path + "/"
        process.environment = environment
        let id = UUID().uuidString
        let outURL = scratch.appendingPathComponent("stdout-\(id)"), errURL = scratch.appendingPathComponent("stderr-\(id)")
        fm.createFile(atPath: outURL.path, contents: nil); fm.createFile(atPath: errURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: outURL), err = try FileHandle(forWritingTo: errURL)
        defer { try? out.close(); try? err.close() }
        process.standardOutput = out; process.standardError = err
        // The end comes through the termination handler: `waitUntilExit` on a task's thread can miss a quick exit and
        // wait forever.
        let (ended, ending) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in ending.finish() }
        try process.run()
        let pid = process.processIdentifier
        started?(pid)
        let watchdog = Task { try await Task.sleep(for: .seconds(timeout)); kill(pid, SIGKILL) }
        for await _ in ended {}
        watchdog.cancel()
        return Run(status: process.terminationStatus, stdout: (try? String(contentsOf: outURL, encoding: .utf8)) ?? "",
                   stderr: (try? String(contentsOf: errURL, encoding: .utf8)) ?? "")
    }

    /// The 8 s recording, with room above the head, made once per test process.
    actor Recording {
        static let one = Recording()
        private var made: Task<URL, any Error>?
        func get() async throws -> URL {
            if let made { return try await made.value }
            let task = Task { () async throws -> URL in
                let photo = ScenesFixture.shared.appendingPathComponent("fixtures/person-mask/long-hair.jpg")
                let cutout = try await TestScene.cutout(photo: photo)
                let video = ScenesFixture.temporary("cli-recording").appendingPathComponent("person.mov")
                // Room above the head for the words behind it.
                try await TestVideo.write(TestScene.single(cutout, size: CGSize(width: size.width, height: size.height), headroom: 0.25),
                                          options: TestVideo.Options(duration: 8), to: video)
                return video
            }
            made = task
            return try await task.value
        }
    }

    /// A project on the recording with the golden project's words, two cuts and a corrected word, and no graphics yet.
    static func project(in folder: URL) async throws -> URL {
        let video = try await Recording.one.get()
        var project = try ProjectJSON.decode(Data(contentsOf: ScenesFixture.shared.appendingPathComponent("fixtures/scenes/v11-project.voxclip")))
        let bytes = try #require(try FileManager.default.attributesOfItem(atPath: video.path)[.size] as? NSNumber)
        project.media.source = MediaReference(absolutePath: video.path, sizeBytes: bytes.int64Value, durationSeconds: 8,
                                              contentKey: try JSONProjectStore.contentKey(for: video),
                                              video: MediaVideo(width: size.width, height: size.height, frameRate: 30))
        project.scenes = []
        project.clipEffects = []
        project.edits.cutWordIds = ["w6", "w13"]
        project.edits.corrections = ["w14": "newest"]
        let url = folder.appendingPathComponent("story.voxclip")
        try await JSONProjectStore().save(project, to: url)
        return url
    }

    /// The beats' words, for `scene add`.
    static func anchors(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("anchors.json")
        try ScenesFixture.json([
            "title": "Eleven months", "layers": ["behind", "front"], "captions": "shown",
            "beats": [["id": "words", "name": "Eleven months", "firstWordId": "w2", "lastWordId": "w4", "startOffset": -0.2, "endOffset": 0.3],
                      ["id": "chart", "name": "The chart", "firstWordId": "w9", "lastWordId": "w12", "startOffset": 0, "endOffset": 0.5]],
        ]).write(to: url)
        return url
    }

    /// Every frame of a movie, decoded as BGRA, by frame number at 30 fps.
    static func frames(_ movie: URL, _ wanted: Set<Int>) async throws -> [Int: [UInt8]] {
        let asset = AVURLAsset(url: movie)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        return try await MediaReadQueue.run {
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var frames: [Int: [UInt8]] = [:]
            while let sample = MediaReadQueue.copyNext(output) {
                let index = Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds * 30).rounded())
                if wanted.contains(index), let buffer = CMSampleBufferGetImageBuffer(sample) { frames[index] = packed(buffer) }
            }
            return frames
        }
    }

    /// Pixels of rows `rows` where `a` and `b` differ by more than 24 in a channel (well above the encoder's noise).
    static func changed(_ a: [UInt8], _ b: [UInt8], rows: Range<Int>) -> Int {
        var count = 0
        for y in rows { for x in 0..<size.width {
            let i = (y * size.width + x) * 4
            if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 24 }) { count += 1 }
        } }
        return count
    }

    static func writePNG(_ bytes: [UInt8], to url: URL) throws {
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let image = try #require(CGImage(width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size.width * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    /// Add, check, export, remove: the graphics are drawn where their words are, follow the cuts, and are gone after
    /// `remove`; the page goes into VoxClip's data by its digest and this Mac allows it.
    @Test func addCheckExportAndRemove() async throws {
        let folder = ScenesFixture.temporary("cli")
        let projectURL = try await Self.project(in: folder)
        let anchors = try Self.anchors(in: folder)
        let page = ScenesFixture.page("story")
        let add = try await Self.cli(["scene", "add", "--project", projectURL.path, "--clip", "1", "--folder", page.path,
                                      "--anchors", anchors.path, "--json"], in: folder)
        try #require(add.status == 0, "\(add)")
        let asset = try #require(add.json["asset"] as? String)
        #expect(add.json["sceneId"] as? String == "scene-clip-main" && add.json["shapes"] as? [String] == ["9:16"], "\(add)")
        let assets = SceneAssets(root: folder.appendingPathComponent("data/Scenes", isDirectory: true))
        #expect(assets.isAllowed(asset) && (try? assets.check(asset)) != nil)
        let saved = try await JSONProjectStore().load(from: projectURL)
        let scene = try #require(saved.scenes.first)
        #expect(scene.clipId == "clip-main" && scene.layers == [.behind, .front] && scene.beats.map(\.id) == ["words", "chart"])
        if case .object(let variant) = scene.variants["9:16"], case .array(let beats) = variant["beats"] {
            #expect(beats.allSatisfy { if case .object(let b) = $0 { b["start"] == nil && b["end"] == nil } else { false } }, "VoxClip writes the times")
        } else { Issue.record("no 9:16 variant: \(scene.variants)") }

        let again = try await Self.cli(["scene", "add", "--project", projectURL.path, "--clip", "clip-main", "--folder", page.path,
                                        "--anchors", anchors.path], in: folder)
        #expect(again.status != 0 && again.stderr.contains("This clip has graphics already. Add --replace to replace them."), "\(again)")

        let check = try await Self.cli(["scene", "check", "--project", projectURL.path, "--clip", "clip-main", "--json"], in: folder)
        #expect(check.status == 0 && check.json["drawable"] as? Bool == true, "\(check)")
        let groups = (check.json["groups"] as? [[String: Any]] ?? []).compactMap { $0["frames"] as? [Int] }
        #expect(groups == [[Self.wordsFrames.lowerBound, Self.wordsFrames.upperBound], [Self.chartFrames.lowerBound, Self.chartFrames.upperBound]], "\(check)")
        let checker = check.json["checker"] as? [[String: Any]] ?? []
        #expect(checker.count == 2 && checker.allSatisfy { $0["passed"] as? Bool == true }, "\(check)")
        let wide = try await Self.cli(["scene", "check", "--project", projectURL.path, "--clip", "clip-main", "--aspect", "16:9"], in: folder)
        #expect(wide.status == 8 && wide.stdout.contains("These graphics were made for 9:16, not 16:9."), "\(wide)")

        // The export draws the scene.
        let movie = folder.appendingPathComponent("story.mp4")
        let started = Date()
        let export = try await Self.cli(["export", "--open", projectURL.path, "--clip", "clip-main", "--aspect", "9:16",
                                         "--export", movie.path, "--json", "--quiet"], in: folder)
        let took = Date().timeIntervalSince(started)
        try #require(export.status == 0, "\(export)")
        #expect((export.json["notes"] as? [String] ?? []).isEmpty, "\(export)")
        let drawn = try FileManager.default.subpathsOfDirectory(atPath: folder.appendingPathComponent("data/Cache/scenes").path)
        let onDisk = try drawn.reduce(Int64(0)) { sum, path in
            sum + ((try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("data/Cache/scenes/\(path)").path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        print(String(format: "command-line export with the scene: %.1f s, drawn frames %.1f MB on disk (load %@)", took, Double(onDisk) / 1e6, SceneDrawTests.load()))

        // Other shapes, FCPXML and subtitles leave the graphics out and say so.
        let other = try await Self.cli(["export", "--open", projectURL.path, "--clip", "clip-main", "--aspect", "16:9",
                                        "--export", folder.appendingPathComponent("wide.mp4").path, "--json", "--quiet"], in: folder)
        #expect(other.status == 0 && (other.json["notes"] as? [String]) == ["This clip's graphics were made for 9:16, so this export has none."], "\(other)")
        let timeline = try await Self.cli(["export", "--open", projectURL.path, "--clip", "clip-main", "--format", "fcpxml",
                                           "--export", folder.appendingPathComponent("story.fcpxml").path, "--json", "--quiet"], in: folder)
        #expect(timeline.status == 0 && (timeline.json["notes"] as? [String]) == [ProjectScenes.leftOutNotice], "\(timeline)")
        let subtitles = try await Self.cli(["export", "--open", projectURL.path, "--clip", "clip-main", "--aspect", "9:16",
                                            "--export", folder.appendingPathComponent("again.mp4").path,
                                            "--srt", folder.appendingPathComponent("story.srt").path, "--json"], in: folder)
        #expect(subtitles.status == 0 && (subtitles.json["notes"] as? [String]) == [ProjectScenes.leftOutNotice], "\(subtitles)")
        #expect(subtitles.stderr.contains("Note: " + ProjectScenes.leftOutNotice), "\(subtitles)")

        // Remove: the same export without the graphics.
        let remove = try await Self.cli(["scene", "remove", "--project", projectURL.path, "--clip", "1", "--json"], in: folder)
        #expect(remove.status == 0, "\(remove)")
        #expect(try await JSONProjectStore().load(from: projectURL).scenes.isEmpty)
        let plainMovie = folder.appendingPathComponent("plain.mp4")
        let plain = try await Self.cli(["export", "--open", projectURL.path, "--clip", "clip-main", "--aspect", "9:16",
                                        "--export", plainMovie.path, "--json", "--quiet"], in: folder)
        try #require(plain.status == 0, "\(plain)")

        // Eight frames: before, at the start of, in the middle of and after each graphic, and the words behind the head.
        let picks: [(String, Int)] = [("1-before-words", 3), ("2-words-start", Self.wordsFrames.lowerBound + 2), ("3-words-middle", 39),
                                      ("4-after-words", 80), ("5-chart-start", Self.chartFrames.lowerBound + 3), ("6-chart-middle", 142),
                                      ("7-after-chart", 195), ("8-words-behind-head", 60)]
        let wanted = Set(picks.map(\.1))
        let with = try await Self.frames(movie, wanted), without = try await Self.frames(plainMovie, wanted)
        try #require(with.count == wanted.count && without.count == wanted.count, "frames \(with.keys.sorted()) and \(without.keys.sorted())")
        let top = 0..<(Self.size.height * 2 / 5), chart = (Self.size.height * 7 / 100)..<(Self.size.height * 32 / 100)
        for frame in [39, 60] { #expect(Self.changed(with[frame]!, without[frame]!, rows: top) > 20_000, "words behind the head at \(frame)") }
        #expect(Self.changed(with[142]!, without[142]!, rows: chart) > 50_000, "the chart in front")
        for frame in [3, 80, 195] {
            #expect(Self.changed(with[frame]!, without[frame]!, rows: 0..<Self.size.height) < 500, "nothing drawn at \(frame)")
        }
        if let keep = ProcessInfo.processInfo.environment["VOXCLIP_SCENE_PROOF_DIR"], !keep.isEmpty {
            let proof = URL(fileURLWithPath: keep, isDirectory: true)
            try FileManager.default.createDirectory(at: proof, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: proof.appendingPathComponent("story.mp4"))
            try FileManager.default.copyItem(at: movie, to: proof.appendingPathComponent("story.mp4"))
            for (name, frame) in picks { try Self.writePNG(with[frame]!, to: proof.appendingPathComponent("frame-\(name)-\(frame).png")) }
            print("kept the video and its frames in \(proof.path)")
        }
    }

    /// A clip number is checked before anything is taken from it, and an add that is refused allows and stores no folder
    /// (review 4b, 18 and "later").
    @Test func aBadClipOrAnchorChangesNothing() async throws {
        let folder = ScenesFixture.temporary("cli-bad")
        let projectURL = try await Self.project(in: folder)
        let page = ScenesFixture.page("story"), anchors = try Self.anchors(in: folder)
        for clip in ["-9223372036854775808", "0", "3", "9223372036854775807"] {
            let run = try await Self.cli(["scene", "add", "--project", projectURL.path, "--clip=\(clip)", "--folder", page.path, "--anchors", anchors.path], in: folder)
            #expect(run.status != 0 && run.stderr.contains("The requested clip does not exist."), "clip \(clip): \(run)")
        }
        let wrong = folder.appendingPathComponent("wrong.json")
        try ScenesFixture.json(["layers": ["front"], "beats": [["id": "words", "firstWordId": "w2", "lastWordId": "w99"]]]).write(to: wrong)
        let refused = try await Self.cli(["scene", "add", "--project", projectURL.path, "--clip", "1", "--folder", page.path, "--anchors", wrong.path], in: folder)
        #expect(refused.status != 0, "\(refused)")
        let scenes = folder.appendingPathComponent("data/Scenes", isDirectory: true)
        let digest = try SceneAssets.digest(of: page)
        #expect(!SceneAssets(root: scenes).isAllowed(digest) && !FileManager.default.fileExists(atPath: SceneAssets(root: scenes).folder(digest).path),
                "nothing allowed or stored: \(refused)")
        #expect(try await JSONProjectStore().load(from: projectURL).scenes.isEmpty)
    }

    /// The lead's step 4b: `scene add` comes through the chat's one way in (`SceneToolHost.admit`), so the checker runs on
    /// every shape before anything is stored: a page it refuses is neither stored nor allowed, and the project is unchanged.
    @Test func aPageTheCheckerRefusesIsNotAdded() async throws {
        let folder = ScenesFixture.temporary("cli-refused")
        let projectURL = try await Self.project(in: folder)
        let page = folder.appendingPathComponent("page", isDirectory: true)
        try FileManager.default.copyItem(at: ScenesFixture.page("story"), to: page)
        let index = page.appendingPathComponent("index.html")
        try String(contentsOf: index, encoding: .utf8).replacingOccurrences(of: "</body>", with: "<img src=\"missing.png\"></body>")
            .write(to: index, atomically: true, encoding: .utf8)
        let run = try await Self.cli(["scene", "add", "--project", projectURL.path, "--clip", "1", "--folder", page.path,
                                      "--anchors", try Self.anchors(in: folder).path], in: folder)
        #expect(run.status != 0 && run.stderr.contains("the page has problems at 9:16") && run.stderr.contains("missing.png"), "\(run)")
        let scenes = SceneAssets(root: folder.appendingPathComponent("data/Scenes", isDirectory: true))
        let digest = try SceneAssets.digest(of: page)
        #expect(!scenes.isAllowed(digest) && !FileManager.default.fileExists(atPath: scenes.folder(digest).path), "nothing allowed or stored")
        #expect(try await JSONProjectStore().load(from: projectURL).scenes.isEmpty)
    }

    /// A scene that can't be drawn: `scene check` and `check` say why, the export fails in plain words and leaves no file.
    @Test func aSceneThatCantBeDrawnSaysWhy() async throws {
        let folder = ScenesFixture.temporary("cli-gone")
        let projectURL = try await Self.project(in: folder)
        let add = try await Self.cli(["scene", "add", "--project", projectURL.path, "--clip", "1", "--folder", ScenesFixture.page("story").path,
                                      "--anchors", try Self.anchors(in: folder).path, "--json"], in: folder)
        let asset = try #require(add.json["asset"] as? String, "\(add)")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("data/Scenes/\(asset)"))
        let check = try await Self.cli(["scene", "check", "--project", projectURL.path, "--clip", "clip-main"], in: folder)
        #expect(check.status == 8 && check.stdout.contains("Problem: The scene's files are not on this Mac."), "\(check)")
        let movie = folder.appendingPathComponent("gone.mp4")
        let export = try await Self.cli(["export", "--open", projectURL.path, "--clip", "clip-main", "--aspect", "9:16",
                                         "--export", movie.path, "--json", "--quiet"], in: folder)
        #expect(export.status != 0 && (export.stdout + export.stderr).contains("The scene's files are not on this Mac."), "\(export)")
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        // `check` of an earlier export gets a line for the graphics.
        let earlier = folder.appendingPathComponent("earlier.mp4")
        try FileManager.default.copyItem(at: try await Recording.one.get(), to: earlier)
        let checked = try await Self.cli(["check", "--project", projectURL.path, "--clip", "clip-main", earlier.path], in: folder)
        #expect(checked.stdout.contains("The scene's files are not on this Mac."), "\(checked)")
    }

    /// The command line's process number, once it started (a class: the hosted Xcode 26 refuses a captured local Mutex).
    final class Started: Sendable { let pid = Mutex<Int32>(0) }

    /// Whether process `pid` has a child now: the scene helper, which `scene add` starts after it loaded the project.
    static func hasChild(_ pid: Int32) -> Bool {
        var children = [pid_t](repeating: 0, count: 64)
        return proc_listchildpids(pid, &children, Int32(MemoryLayout<pid_t>.size * children.count)) > 0
    }

    /// Review 5, cause 8 (finding 5): a project saved elsewhere while `scene add` checks its page is never overwritten.
    /// Once the add's checker runs, the project is saved with one more cut; the add then refuses and keeps that save.
    @Test func anAddNeverOverwritesAProjectSavedWhileItChecked() async throws {
        let folder = ScenesFixture.temporary("cli-saved-meanwhile")
        let projectURL = try await Self.project(in: folder)
        let anchors = try Self.anchors(in: folder)
        let page = ScenesFixture.page("story")
        let started = Started()
        let add = Task {
            try await Self.cli(["scene", "add", "--project", projectURL.path, "--clip", "1", "--folder", page.path, "--anchors", anchors.path],
                               in: folder, started: { pid in started.pid.withLock { $0 = pid } })
        }
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            let pid = started.pid.withLock { $0 }
            if pid > 0, Self.hasChild(pid) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = started.pid.withLock { $0 }
        try #require(pid > 0 && Self.hasChild(pid), "the add's checker started")
        var project = try await JSONProjectStore().load(from: projectURL)
        project.edits.cutWordIds.append("w7")
        try await JSONProjectStore().save(project, to: projectURL)
        let saved = try Data(contentsOf: projectURL)
        let run = try await add.value
        #expect(run.status != 0, "\(run)")
        #expect((run.stdout + run.stderr).contains("The project file changed meanwhile. Nothing was saved; run the command again."), "\(run)")
        #expect(try Data(contentsOf: projectURL) == saved, "the project saved meanwhile is kept")
    }
}
