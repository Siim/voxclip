import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import VoxClipMedia
import VoxClipCore
import VoxClipSceneClient

/// The cache's files without a page (scene plan 4b, decision 1): lossless, one file per 30 frames and layer, written
/// whole and never changed, evicted least recently used first and never while a project uses it.
@Suite struct SceneFrameStoreTests {
    static let key = String(repeating: "ab", count: 32)

    /// Frames of every kind: a soft rectangle, one corner pixel, nothing, and noise in every byte (which does not compress).
    static func frames() -> [CVPixelBuffer] {
        let soft = buffer(), corner = buffer(), empty = buffer(), noise = buffer()
        fill(soft, (200..<900, 300..<1500)) { x, y in
            let a = UInt8((x + y) % 256), c = UInt8(Int(a) * ((x / 7) % 256) / 255)
            return (c, c / 2, c, a)
        }
        fill(corner, (1079..<1080, 1919..<1920)) { _, _ in (1, 2, 3, 4) }
        fill(empty, (0..<0, 0..<0)) { _, _ in (0, 0, 0, 0) }
        var random = SystemRandomNumberGenerator()
        fill(noise, (0..<1080, 0..<1920)) { _, _ in
            let v = random.next() as UInt32
            return (UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 24))
        }
        return [soft, corner, empty, noise]
    }

    @Test(arguments: SceneFrameStore.Codec.allCases) func framesComeBackByteForByte(codec: SceneFrameStore.Codec) throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary(), codec: codec)
        let frames = Self.frames()
        var encoded = try frames.map { try store.encode($0) }
        #expect(encoded[2] == .empty)
        #expect(encoded[3].raw, "noise is stored as it is")
        #expect(!encoded[0].raw && encoded[0].x == 200 && encoded[0].y == 300 && encoded[0].width == 700 && encoded[0].height == 1200)
        #expect(encoded[1].x == 1079 && encoded[1].y == 1919 && encoded[1].width == 1 && encoded[1].height == 1)
        encoded += Array(repeating: .empty, count: SceneFrameStore.framesPerFile - encoded.count)
        try store.write(Self.key, .front, chunk: 3, width: 1080, height: 1920, encoded: encoded)
        for (i, original) in frames.enumerated() {
            let out = buffer()
            fill(out, (0..<10, 0..<10)) { _, _ in (9, 9, 9, 9) }
            #expect(store.decode(Self.key, .front, 90 + i, into: out))
            #expect(packed(out) == packed(original), "frame \(90 + i)")
        }
        #expect(store.frame(Self.key, .front, 119) == .empty)
        #expect(store.frame(Self.key, .front, 120) == nil, "chunk 4 is not drawn")
        #expect(store.frame(Self.key, .behind, 90) == nil, "nor is the layer behind")
        #expect(store.frame(Self.key, .front, -1) == nil)
    }

    @Test func aChunkIsNeverChanged() throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary())
        let frames = Self.frames()
        try store.write(Self.key, .behind, chunk: 0, width: 1080, height: 1920, encoded: [try store.encode(frames[0])])
        let url = store.file(Self.key, .behind, chunk: 0), before = try Data(contentsOf: url)
        try store.write(Self.key, .behind, chunk: 0, width: 1080, height: 1920, encoded: [try store.encode(frames[1])])
        #expect(try Data(contentsOf: url) == before)
        let out = buffer()
        #expect(store.decode(Self.key, .behind, 0, into: out) && packed(out) == packed(frames[0]))
        let left = try FileManager.default.contentsOfDirectory(atPath: store.folder(Self.key).path)
        #expect(left == ["behind-0.vxsf"], "\(left)")
    }

    /// Every frame carries a tag (SHA-256 of its entry and payload), checked on every read; the reader also checks every
    /// entry against the file. A damaged file is removed and its frames count as not drawn.
    @Test func aDamagedChunkIsRemovedToBeDrawnAgain() throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary())
        let frame = try store.encode(Self.frames()[0])
        /// Writes frame 0's tag again, so that only the reader's other checks can see the damage.
        func retag(_ data: inout Data) {
            let at = SceneFrameChunk.headerBytes
            let offset = Int(data[(at + 8)..<(at + 16)].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            let length = Int(data[(at + 16)..<(at + 20)].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            let entry = Data(data[at..<(at + 24)]), payload = Data(data[min(offset, data.count)..<min(offset + length, data.count)])
            let tag = entry.withUnsafeBytes { e in payload.withUnsafeBytes { SceneFrameChunk.tag(entry: e, payload: $0) } }
            data.replaceSubrange((at + 24)..<(at + 32), with: tag)
        }
        let cases: [(String, (inout Data) -> Void)] = [
            ("short", { $0.removeLast(100) }),
            ("payload", { $0[$0.count - 500] ^= 0x10 }),
            ("magic", { $0[0] = UInt8(ascii: "X") }),
            ("tag", { $0[SceneFrameChunk.headerBytes + 24] ^= 1 }),
            ("place", { $0[SceneFrameChunk.headerBytes] ^= 1 }), // x 200 → 201: in the frame, but not where it was drawn
            ("length", { $0.replaceSubrange(40..<44, with: [0xff, 0xff, 0xff, 0x00]) }),
            ("columns, tagged again", { $0.replaceSubrange(28..<30, with: [0x00, 0x08]); retag(&$0) }), // 2,048 columns from 200
            ("entries", { $0.replaceSubrange(20..<24, with: [30, 0, 0, 0]) }), // 30 entries in a file with one
        ]
        for (n, (damage, change)) in cases.enumerated() {
            let key = String(format: "%064x", n)
            try store.write(key, .front, chunk: 0, width: 1080, height: 1920, encoded: [frame])
            let url = store.file(key, .front, chunk: 0)
            var data = try Data(contentsOf: url)
            change(&data)
            try FileManager.default.removeItem(at: url)
            try data.write(to: url)
            #expect(store.frame(key, .front, 0) == nil, "\(damage)")
            #expect(!store.hasChunk(key, .front, chunk: 0), "\(damage): the damaged file is gone")
        }
    }

    @Test func evictionTakesTheLeastRecentlyUsedAndNeverOneInUse() async throws {
        let cache = ScenesFixture.temporary()
        let store = SceneFrameStore(cache: cache)
        let frame = try store.encode(Self.frames()[0])
        let keys = ["1", "2", "3"].map { String(repeating: $0, count: 64) }
        let now = Date()
        for (age, key) in zip([300.0, 200, 100], keys) {
            try store.write(key, .front, chunk: 0, width: 1080, height: 1920, encoded: [frame])
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: store.folder(key).path)
        }
        // Not the store's: the recordings' cache and other folders stay.
        let other = cache.appendingPathComponent("scenes/notes", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let stale = store.folder(keys[2]).appendingPathComponent(".old.partial")
        try Data([1]).write(to: stale)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: stale.path)
        #expect(store.keys() == keys, "least recently used first")
        let one = SceneFrameStore.size(store.folder(keys[0]))
        // In use through another store of the same folder (a preview's, say): the leases are the folder's.
        let lease = SceneFrameStore(cache: cache).retain(keys[0])
        // The oldest is in use: the two others go, and the store is still above its limit.
        #expect(await store.evict(limitBytes: one) == [keys[1], keys[2]])
        #expect(store.keys() == [keys[0]] && FileManager.default.fileExists(atPath: other.path))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(await store.evict(limitBytes: 0).isEmpty)
        lease.release()
        lease.release()
        #expect(!store.isRetained(keys[0]))
        #expect(await store.evict(limitBytes: 0) == [keys[0]])
        #expect(store.bytes() == 0)
    }

    /// The cache's passes trim the drawn frames too: Clear cache removes every key not in use.
    @Test func theCachePassesTrimTheDrawnFrames() async throws {
        let cache = ScenesFixture.temporary("cache")
        let store = SceneFrameStore(cache: cache)
        let keys = ["8", "9"].map { String(repeating: $0, count: 64) }
        for key in keys { try store.write(key, .front, chunk: 0, width: 1080, height: 1920, encoded: [.empty]) }
        let lease = store.retain(keys[1])
        let scheduler = CacheEvictionScheduler(store: CacheStore(cache: cache), log: QuietLog(), limitBytes: { 0 },
                                               alsoEvict: { limit in await SceneFrameStore(cache: cache).evict(limitBytes: limit) })
        await scheduler.clearCache()
        #expect(store.keys() == [keys[1]])
        lease.release()
    }

    @Test func aLeaseEndsWhenItIsDropped() {
        let store = SceneFrameStore(cache: ScenesFixture.temporary())
        do {
            let a = store.retain(Self.key), b = store.retain(Self.key)
            a.release()
            #expect(store.isRetained(Self.key))
            _ = b
        }
        #expect(!store.isRetained(Self.key))
    }

    @Test func readingTouchesTheKeyAtMostOnceAMinute() throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary())
        try store.write(Self.key, .front, chunk: 0, width: 1080, height: 1920, encoded: [.empty])
        let old = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: store.folder(Self.key).path)
        let t = Date()
        store.touch(Self.key, now: t)
        func used() throws -> Date { try FileManager.default.attributesOfItem(atPath: store.folder(Self.key).path)[.modificationDate] as! Date }
        #expect(abs(try used().timeIntervalSince(t)) < 1)
        store.touch(Self.key, now: t.addingTimeInterval(30))
        #expect(abs(try used().timeIntervalSince(t)) < 1, "not again within a minute")
        store.touch(Self.key, now: t.addingTimeInterval(61))
        #expect(abs(try used().timeIntervalSince(t.addingTimeInterval(61))) < 1)
    }
}

/// What is drawn, and in which order (scene plan 4b, decisions 1 and 2).
@Suite struct SceneDrawOrderTests {
    static func job(_ frames: [Range<Int>], count: Int, layers: [SceneLayer] = [.behind, .front]) -> SceneDrawJob {
        let key = SceneFrameKey(asset: String(repeating: "c", count: 64), data: Data("{}".utf8), width: 1080, height: 1920, fps: 30,
                                frameCount: count, layers: layers, helper: SceneHelperIdentity(version: "1 (1)", digest: "d"), systemBuild: "x")
        return SceneDrawJob(key: key, folder: URL(fileURLWithPath: "/nowhere"), frames: frames)
    }

    @Test func onlyChunksWithABeatAreDrawn() {
        let job = Self.job([9..<75, 120..<195], count: 300)
        #expect(job.chunks == [0, 1, 2, 4, 5, 6])
        #expect(job.frames(in: 2) == [60..<75])
        #expect(job.frames(in: 3).isEmpty)
        #expect(job.frames(in: 6) == [180..<195])
        let ends = Self.job([0..<5, 28..<31, 31..<32], count: 32)
        #expect(ends.chunks == [0, 1] && ends.frames(in: 1) == [30..<31, 31..<32])
    }

    @Test func thePlayheadsChunksComeFirstThenOnwardsThenBack() throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary())
        let queue = SceneDrawQueue(store: store, helper: { throw SceneError.helperUnavailable("not in this test") })
        let job = Self.job([0..<420], count: 420)
        #expect(queue.missing(job) == Array(0...13))
        #expect(queue.missing(job, around: 200) == [6, 7, 8, 9, 10, 11, 12, 13, 5, 4, 3, 2, 1, 0])
        // A chunk drawn for every layer is done; drawn for one layer only, it is still missing.
        for layer in [SceneLayer.behind, .front] { try store.write(job.key.value, layer, chunk: 7, width: 1080, height: 1920, encoded: [.empty]) }
        try store.write(job.key.value, .front, chunk: 8, width: 1080, height: 1920, encoded: [.empty])
        #expect(queue.missing(job, around: 200) == [6, 8, 9, 10, 11, 12, 13, 5, 4, 3, 2, 1, 0])
        #expect(queue.missing(job, around: 9999) == [13, 12, 11, 10, 9, 8, 6, 5, 4, 3, 2, 1, 0])
    }

    @Test func nothingMissingStartsNoHelper() async throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary())
        let queue = SceneDrawQueue(store: store, helper: { throw SceneError.helperUnavailable("not in this test") })
        let job = Self.job([0..<10], count: 10, layers: [.front])
        try store.write(job.key.value, .front, chunk: 0, width: 1080, height: 1920, encoded: [.empty])
        let seen = Mutex<[SceneDrawProgress]>([])
        try await queue.draw(job) { p in seen.withLock { $0.append(p) } }
        #expect(seen.withLock { $0 } == [.ready])
        await #expect(throws: SceneError.helperUnavailable("not in this test")) {
            try await queue.draw(Self.job([0..<10], count: 11, layers: [.front]))
        }
    }
}

/// The key holds everything that changes a pixel: a wrong key shows old graphics.
@Suite struct SceneFrameKeyTests {
    static let base = SceneFrameKey(asset: String(repeating: "a", count: 64), data: Data(#"{"x":1}"#.utf8), width: 1080, height: 1920, fps: 30,
                                    frameCount: 900, layers: [.behind, .front], helper: SceneHelperIdentity(version: "0.1.0 (2)", digest: "aa"),
                                    systemBuild: "27A100")

    @Test func everyPartChangesTheKey() {
        let b = Self.base
        let changed = [
            SceneFrameKey(asset: String(repeating: "b", count: 64), data: b.data, width: b.width, height: b.height, fps: b.fps, frameCount: b.frameCount, layers: b.layers, helper: b.helper, systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: Data(#"{"x":2}"#.utf8), width: b.width, height: b.height, fps: b.fps, frameCount: b.frameCount, layers: b.layers, helper: b.helper, systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: 1920, height: 1080, fps: b.fps, frameCount: b.frameCount, layers: b.layers, helper: b.helper, systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: 1350, fps: b.fps, frameCount: b.frameCount, layers: b.layers, helper: b.helper, systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: b.height, fps: 29.97, frameCount: b.frameCount, layers: b.layers, helper: b.helper, systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: b.height, fps: b.fps, frameCount: 901, layers: b.layers, helper: b.helper, systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: b.height, fps: b.fps, frameCount: b.frameCount, layers: [.under, .behind, .front], helper: b.helper, systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: b.height, fps: b.fps, frameCount: b.frameCount, layers: b.layers, helper: SceneHelperIdentity(version: "0.1.0 (3)", digest: "aa"), systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: b.height, fps: b.fps, frameCount: b.frameCount, layers: b.layers, helper: SceneHelperIdentity(version: "0.1.0 (2)", digest: "ab"), systemBuild: b.systemBuild),
            SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: b.height, fps: b.fps, frameCount: b.frameCount, layers: b.layers, helper: b.helper, systemBuild: "27A101"),
        ]
        let values = Set(changed.map(\.value) + [b.value])
        #expect(values.count == changed.count + 1)
        #expect(values.allSatisfy { $0.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil })
        let same = SceneFrameKey(asset: b.asset, data: b.data, width: b.width, height: b.height, fps: b.fps, frameCount: b.frameCount,
                                 layers: b.layers, helper: b.helper, systemBuild: b.systemBuild)
        #expect(same.value == b.value)
        #expect(!SceneFrameKey.currentSystemBuild.isEmpty && SceneFrameKey.currentSystemBuild != "unknown")
    }

    /// The helper carries the app's version and build (tools/release/version.py ties them), and its own bytes count too.
    @Test func theHelperIsKnownByItsVersionAndItsBytes() throws {
        let built = try ScenesFixture.helper()
        let app = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: ScenesFixture.packageRoot.appendingPathComponent("Sources/VoxClip/Info.plist")), format: nil) as! [String: Any]
        let identity = try SceneHelperIdentity.of(built)
        #expect(identity.version == "\(app["CFBundleShortVersionString"]!) (\(app["CFBundleVersion"]!))")
        #expect(identity.digest.count == 64)
        let copy = ScenesFixture.temporary().appendingPathComponent("voxclip-scene")
        try FileManager.default.copyItem(at: built, to: copy)
        #expect(try SceneHelperIdentity.of(copy) == identity)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        let changed = try SceneHelperIdentity.of(copy)
        #expect(changed.version == identity.version && changed.digest != identity.digest)
    }
}

/// A log that keeps nothing.
struct QuietLog: Logger {
    func write(_ entry: LogEntry) async {}
}
