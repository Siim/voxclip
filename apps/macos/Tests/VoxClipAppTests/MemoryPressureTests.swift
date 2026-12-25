#if DEBUG
import CoreGraphics
import Foundation
import Testing
import VoxClipCore
@testable import VoxClip

/// Memory Finding 7: the frame cache is bounded by bytes, not by a count of frames that can each be 8 MB, and memory
/// pressure clears only what can be rebuilt (decoded frames and waveforms, both read again from disk or media).
@Suite(.serialized, .timeLimit(.minutes(2)), .offlineFixtures)
@MainActor struct MemoryPressureTests {
    private func media(_ name: String) throws -> URL {
        try SharedResources.locate().root.appendingPathComponent("fixtures/media/\(name)")
    }

    @Test func decodedFramesStayWithinTheirByteBudget() async throws {
        let cache = ThumbnailCache()
        let video = try media("bars-1080p.mp4")
        // Full-size 1080p frames at six times: about 8 MB each, 50 MB in all, far under the old 256-frame count.
        for index in 0..<6 {
            let result = await cache.frame(of: video, contentKey: "bars", at: Double(index) * 0.3, scope: 0...2,
                                           filling: CGSize(width: 1920, height: 1080), cache: nil)
            guard case .frame? = result else { Issue.record("no frame at \(index)"); return }
        }
        let count = await cache.count, bytes = await cache.byteCount
        #expect(count >= 1)
        #expect(bytes <= ThumbnailCache.byteBudget, "\(count) frames hold \(bytes) bytes")
    }

    @Test func memoryPressureClearsWhatCanBeRebuilt() async throws {
        let thumbnails = ThumbnailCache(), waveforms = WaveformCache()
        _ = await thumbnails.frame(of: try media("bars-1080p.mp4"), contentKey: "bars", at: 0.5, scope: 0...2,
                                   filling: CGSize(width: 280, height: 158), cache: nil)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-pressure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let audio = try media("fillers-chirp.mp4")
        _ = await waveforms.load(WaveformCache.Key(contentKey: try JSONProjectStore.contentKey(for: audio), source: audio, cache: scratch))
        try #require(await thumbnails.count == 1)
        try #require(await waveforms.count == 1)

        await AppModel.relieveMemoryPressure(thumbnails: thumbnails, waveforms: waveforms, speakerModels: nil)
        #expect(await thumbnails.count == 0)
        #expect(await waveforms.count == 0)
        // Both come back on the next use.
        let again = await thumbnails.frame(of: try media("bars-1080p.mp4"), contentKey: "bars", at: 0.5, scope: 0...2,
                                           filling: CGSize(width: 280, height: 158), cache: nil)
        guard case .frame? = again else { Issue.record("the frame is read again after a purge"); return }
        #expect(await thumbnails.count == 1)
    }
}
#endif
