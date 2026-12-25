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

    /// A full Recent list of portrait phone videos fits the frame budget (review 2b B7): 20 posters as a Recent card
    /// asks for them (280 × 158 points, a 562 × 996 pixel box at 2x, about 2.1 MB each for a 9:16 picture) all stay in
    /// memory, so a second pass reads none of them again.
    @Test func aRecentListOfPortraitPostersStaysInMemory() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-posters-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let context = try #require(CGContext(data: nil, width: 560, height: 996, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 560, height: 996))
        let portrait = try #require(context.makeImage())
        let keys = (0..<20).map { String(format: "%064x", $0 + 1) }
        for key in keys {
            // The poster a Recent card's first look wrote: frame time 0.5 s, the 562 × 996 box.
            let folder = try #require(ThumbnailCache.posterFolder(in: scratch, contentKey: key, create: true))
            ThumbnailCache.writePoster(portrait, to: folder.appendingPathComponent("poster-5-562x996.jpg"))
        }
        let cache = ThumbnailCache(), missing = scratch.appendingPathComponent("no-media.mp4")
        for key in keys {
            let result = await cache.frame(of: missing, contentKey: key, at: 0.5, scope: 0...1, filling: CGSize(width: 280, height: 158), cache: scratch)
            guard case .frame? = result else { Issue.record("no poster for \(key)"); return }
        }
        let count = await cache.count, bytes = await cache.byteCount
        #expect(count == 20, "\(count) of 20 posters stay (\(bytes) bytes)")
        #expect(bytes <= ThumbnailCache.byteBudget)
    }

    /// Under memory pressure the loaded speaker model is demoted to a weak reference (review 2b B8): while a check or a use
    /// guard still holds it, the next check gets that same model back with no second load; once nothing holds it, it is
    /// freed and the next check loads it again.
    @Test func aDemotedSpeakerModelIsReusedWhileHeldAndFreedOtherwise() async throws {
        final class Model {}
        let cache = DemotableCache<Model>()
        var loads = 0
        func load() -> Model { loads += 1; return Model() }
        var held: Model? = await cache.value { load() }
        weak var freed = held
        cache.demote()
        do {
            let again = await cache.value { load() }
            #expect(again === held && loads == 1, "held elsewhere: the same model, loaded once")
        }
        cache.demote()
        held = nil
        #expect(freed == nil, "nothing holds it: freed")
        _ = await cache.value { load() }
        #expect(loads == 2, "the next check loads it again")
        cache.removeAll()
        _ = await cache.value { load() }
        #expect(loads == 3, "a removed model is never reused")
    }
}
#endif
