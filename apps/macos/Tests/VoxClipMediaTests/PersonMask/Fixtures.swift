import CoreImage
import CoreMedia
import Foundation
import PersonMaskTestSupport
import VoxClipCore
@testable import VoxClipMedia

/// Test videos made from two approved generated photos (never the owner's footage), each made once per test run.
actor PersonMaskFixtures {
    static let shared = PersonMaskFixtures()

    // In flight or done: an actor lets a second caller in while the first waits, so both share one task
    // (two suites asking for the same video at once must not write the same file together).
    private var cutouts: [String: Task<TestScene.Cutout, any Error>] = [:]
    private var videos: [String: Task<[CMTime], any Error>] = [:]
    private var edits: [String: Task<URL, any Error>] = [:]
    let folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("person-mask-tests-\(ProcessInfo.processInfo.processIdentifier)")

    func cutout(_ name: String) async throws -> TestScene.Cutout {
        if let task = cutouts[name] { return try await task.value }
        // shared/fixtures/person-mask (AGENTS.md rule 1; no SwiftPM resources).
        let url = try SharedResources.locate().root.appendingPathComponent("fixtures/person-mask/\(name).jpg")
        guard FileManager.default.fileExists(atPath: url.path) else { throw TestSceneError("missing fixture \(name)") }
        let task = Task { try await TestScene.cutout(photo: url) }
        cutouts[name] = task
        return try await task.value
    }

    struct Video: Sendable {
        let url: URL
        let scene: TestScene
        let times: [CMTime]
    }

    /// A test video, made once: `name` keys the cache, so the same name must always mean the same settings.
    func video(_ name: String, photo: String = "long-hair", pair: String? = nil, size: CGSize, seconds: Double,
               timing: TestVideo.Timing = .constant(30), hdr: Bool = false, rotated: Bool = false, turnScale: CGFloat = 1,
               proRes: Bool = false, nobody: [Range<Double>]? = nil) async throws -> Video {
        let first = try await cutout(photo)
        var scene = if let pair { TestScene.pair(first, try await cutout(pair), size: size) } else { TestScene.single(first, size: size) }
        if let nobody { scene.nobody = nobody }
        var options = TestVideo.Options(duration: seconds)
        options.timing = timing; options.hdr = hdr; options.rotated = rotated; options.turnScale = turnScale; options.proRes = proRes
        let url = folder.appendingPathComponent("\(name).mov")
        if let task = videos[name] { return Video(url: url, scene: scene, times: try await task.value) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let task = Task { [scene, options] in try await TestVideo.write(scene, options: options, to: url) }
        videos[name] = task
        return Video(url: url, scene: scene, times: try await task.value)
    }

    /// A movie whose track is an edit list over `source`'s samples, made once.
    func edited(_ name: String, from source: Video, _ edits: [TestVideo.Edit]) async throws -> URL {
        if let task = self.edits[name] { return try await task.value }
        let url = folder.appendingPathComponent("\(name).mov")
        let task = Task { try await TestVideo.edited(source.url, edits, to: url); return url }
        self.edits[name] = task
        return try await task.value
    }

    /// An empty folder for one test's masks.
    func maskFolder() throws -> URL {
        let url = folder.appendingPathComponent("masks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // Masks made once per process, by video and key. Never handed out: tests get copies.
    private var made: [String: Task<URL, any Error>] = [:]

    /// All of `video`'s masks, made once per test process with the standard method under `key`, in a folder no test
    /// opens. A mask depends only on its picture (`theSameFrameGivesTheSameMask`), so a copy holds the bytes a test
    /// would make itself.
    private func madeMasks(_ video: Video, key: String) async throws -> URL {
        let name = video.url.deletingPathExtension().lastPathComponent + "-" + MaskStore.folderName(key)
        if let task = made[name] { return try await task.value }
        let target = folder.appendingPathComponent("made-\(name)", isDirectory: true)
        let task = Task {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let masks = try await PersonMasks.open(recording: video.url, contentKey: key, folder: target, visionLanes: 2, shared: false)
            guard try await masks.prepare([masks.facts.timeRange]).isComplete else { throw TestSceneError("\(name): shared masks incomplete") }
            return target
        }
        made[name] = task
        return try await task.value
    }

    /// A folder of the test's own holding a copy of `video`'s masks under `key`: every file, or only file numbers in
    /// `files` (file n holds pictures 30n…30n+29). Whatever the test does to it, no other test sees.
    func copiedMasks(of video: Video, key: String = "recording-1", files: Set<Int>? = nil) async throws -> URL {
        let own = folder.appendingPathComponent("masks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: try await madeMasks(video, key: key), to: own)
        if let files {
            let all = FileManager.default.enumerator(at: own, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            for file in all where file.pathExtension == "vxpm" && !files.contains(Int(file.deletingPathExtension().lastPathComponent) ?? -1) {
                try FileManager.default.removeItem(at: file)
            }
        }
        return own
    }
}

func seconds(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }

func range(_ start: Double, _ end: Double) -> CMTimeRange {
    CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
}
