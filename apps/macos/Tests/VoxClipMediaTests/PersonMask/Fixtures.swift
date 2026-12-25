import CoreImage
import CoreMedia
import Foundation
import PersonMaskTestSupport
import VoxClipCore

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
}

func seconds(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }

func range(_ start: Double, _ end: Double) -> CMTimeRange {
    CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
}
