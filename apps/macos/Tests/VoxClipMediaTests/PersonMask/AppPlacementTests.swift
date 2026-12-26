import CoreGraphics
import Foundation
import ImageIO
import Testing
import VoxClipCore
@testable import VoxClipMedia

/// The prototype turned pictures upright with its own copy of `MediaSupport.orientation`; the app's is used now.
/// Both give the same for all eight turns, so the masks turn exactly as they were measured.
@Suite struct PersonMaskOrientationTests {
    /// The prototype's copy, word for word (planning/prototypes/person-mask, `Recording.orientation`).
    static func prototypeOrientation(_ transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let mirrored = transform.a * transform.d - transform.b * transform.c < 0
        let angle = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
        switch angle {
        case 90: return mirrored ? .leftMirrored : .right
        case -90: return mirrored ? .rightMirrored : .left
        case 180, -180: return mirrored ? .upMirrored : .down
        default: return mirrored ? .downMirrored : .up
        }
    }

    @Test func theAppsOrientationMatchesThePrototypesForAllEightTurns() {
        var seen = Set<UInt32>()
        for degrees in [0.0, 90, 180, 270] {
            for mirrored in [false, true] {
                var t = CGAffineTransform(rotationAngle: degrees * .pi / 180)
                if mirrored { t = CGAffineTransform(scaleX: -1, y: 1).concatenating(t) }
                // As a camera writes it: the turn plus a move back into view.
                t.tx = 1080; t.ty = 1920
                let app = MediaSupport.orientation(t), prototype = Self.prototypeOrientation(t)
                #expect(app == prototype, "\(degrees)°, mirrored \(mirrored): app \(app.rawValue), prototype \(prototype.rawValue)")
                seen.insert(app.rawValue)
            }
        }
        #expect(seen.count == 8, "the eight turns gave \(seen.count) different orientations")
    }
}

extension HeavyMediaTests.PersonMaskTests {
    /// In the app the masks live in the recording's cache entry, beside its frame analysis, and the cache's first
    /// eviction pass removes them with the rest of what can be made again; the raw transcripts stay.
    @Test func masksLiveInTheCacheEntryAndAreRemovedWithIt() async throws {
        let video = try await PersonMaskFixtures.shared.video("portrait-4s", size: portrait, seconds: 4)
        let data = try await PersonMaskFixtures.shared.maskFolder()
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": data.path])
        let key = String(repeating: "ab", count: 32)
        #expect(PersonMasks.cacheFolder(contentKey: "not-a-cache-key", locations: locations, create: true) == nil)
        let masks = try await PersonMasks.open(recording: video.url, contentKey: key, locations: locations)
        try await masks.prepare([range(0, 1)])
        let entry = locations.cache.appendingPathComponent(key, isDirectory: true)
        let folder = entry.appendingPathComponent(PersonMasks.cacheFolderName, isDirectory: true)
        #expect(PersonMasks.cacheFolder(contentKey: key, locations: locations, create: false) == folder)
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.pathExtension == "vxpm" ? $0 : nil } ?? []
        #expect(!files.isEmpty, "no mask file under \(folder.path)")
        // A raw transcript, which may be a paid result, is what the first pass keeps.
        try FileManager.default.createDirectory(at: entry.appendingPathComponent("transcripts"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: entry.appendingPathComponent("transcripts/scribe.json"))
        // "Clear cache": the first pass only, with a cap of 0 (architecture section 8.2).
        try await CacheStore(locations: locations).evict(limitBytes: 0, protectedKeys: [], keepingEnvelopes: true)
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the masks outlived the eviction")
        #expect(FileManager.default.fileExists(atPath: entry.appendingPathComponent("transcripts/scribe.json").path))
    }
}
