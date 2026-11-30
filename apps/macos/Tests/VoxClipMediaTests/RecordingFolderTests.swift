import Foundation
import ImageIO
import Testing
import VoxClipCore
import VoxClipMedia

@Suite struct RecordingFolderTests {
    private struct Probe: MediaProbe {
        func probe(_ source: URL) async throws -> MediaProbeResult {
            .init(durationSeconds: 2, video: .init(width: 16, height: 16, frameRate: 30, rotationDegrees: 0), isPlayable: true)
        }
    }

    @Test(arguments: ["matching", "mismatched", "silent"])
    func listsTheUsableProxyButCopiesTheOriginal(variant: String) async throws {
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/dji-lrf")
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let card = root.appendingPathComponent("card")
        let library = root.appendingPathComponent("library")
        try files.createDirectory(at: card, withIntermediateDirectories: true)
        let original = card.appendingPathComponent("DJI_0001.MP4").resolvingSymlinksInPath()
        try files.copyItem(at: fixture.appendingPathComponent("DJI_0001.MP4"), to: original)
        try files.copyItem(at: fixture.appendingPathComponent("\(variant)/DJI_0001.LRF"), to: card.appendingPathComponent("DJI_0001.lrf"))

        let recordings = try await confirmation(expectedCount: variant == "matching" ? 1 : 0) { listed in
            try await RecordingFolder.scan(card, library: library) { records in
                listed()
                #expect(records.map { $0.url.resolvingSymlinksInPath() } == [original])
                #expect(records.first?.fingerprint == nil)
                #expect(records.first?.media.video?.width == 160)
            }
        }
        #expect(recordings.count == 1)
        let recording = try #require(recordings.first)
        #expect(recording.url.resolvingSymlinksInPath() == original)
        #expect(recording.media.video?.width == (variant == "matching" ? 160 : 640))
        let thumbnail = try await ThumbnailService().thumbnail(source: recording.url, at: 0.5, preview: recording.sidecar)
        let jpeg = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
        if variant == "matching" { #expect(image.width == 160) }
        let decoder = AVFoundationFrameDecoder(previews: recording.sidecar.map { [original: $0] } ?? [:])
        let reader = decoder.reader(source: original, maximumEdge: 480, tolerance: 0.5)
        let frame = try await reader.image(at: 0.5).image
        #expect(frame.width == (variant == "matching" ? 160 : 480))
        let copied = try await RecordingFolder.copy(recording, to: library)
        #expect(copied.pathExtension == "mp4")
        #expect(try Data(contentsOf: copied) == Data(contentsOf: original))
        #expect(try files.contentsOfDirectory(atPath: library.path) == [copied.lastPathComponent])
    }

    @Test func hashesTheWholeFileAndDoesNotReimportRenamedRecordings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("card/DCIM")
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        var bytes = Data(repeating: 0, count: 3_200_001)
        try bytes.write(to: card.appendingPathComponent("A.mov"))
        try bytes.write(to: card.appendingPathComponent("A-copy.mov"))
        bytes[1_600_000] = 1
        try bytes.write(to: card.appendingPathComponent("B.mov"))
        let first = try await RecordingFolder.scan(root.appendingPathComponent("card"), library: library, probe: Probe())
        #expect(first.count == 2)
        let original = try #require(first.first)
        let local = try await RecordingFolder.copy(original, to: library)
        #expect(try Data(contentsOf: local) == Data(contentsOf: original.url))
        try Data().write(to: local.deletingPathExtension().appendingPathExtension("voxclip"))
        let next = try await RecordingFolder.scan(root.appendingPathComponent("card"), library: library, probe: Probe())
        #expect(next.filter(\.imported).map(\.id) == [original.id])
    }
}
