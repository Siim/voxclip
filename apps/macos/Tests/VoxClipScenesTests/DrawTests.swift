import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import VoxClipMedia
import VoxClipSceneClient

/// Drawing pages into the cache with the real helper (scene plan 4b, step 2): the cache gives the helper's own bytes,
/// draws only frames inside beats, restarts a crashed helper once and stops on a broken limit with the reason.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(20)))
struct SceneDrawTests {
    static func job(_ page: String, data: Data? = nil, width: Int = 1080, height: Int = 1920, frames: [Range<Int>], count: Int,
                    layers: [SceneLayer] = [.behind, .front]) throws -> SceneDrawJob {
        let folder = ScenesFixture.page(page)
        let key = SceneFrameKey(asset: try SceneAssets.digest(of: folder), data: try data ?? ScenesFixture.data(page), width: width,
                                height: height, fps: 30, frameCount: count, layers: layers, helper: try SceneHelperIdentity.of(ScenesFixture.helper()))
        return SceneDrawJob(key: key, folder: folder, frames: frames)
    }

    /// Frames from the cache are the frames the helper draws, byte for byte; frames outside beats are empty, and a
    /// chunk with no beat is never drawn. A second drawing of the same job starts nothing.
    @Test func theCacheGivesTheHelpersOwnFrames() async throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary("cache"))
        let queue = SceneDrawQueue(store: store, helper: { try ScenesFixture.helper() })
        // The good page: "11 MONTHS" from 0.5 s to 2.5 s, "HOCKEY STICK" from 3 s; beats here at frames 10…39 and 100…109.
        let job = try Self.job("good", frames: [10..<40, 100..<110], count: 150)
        let seen = Mutex<[SceneDrawProgress]>([])
        try await queue.draw(job, views: 2) { p in seen.withLock { $0.append(p) } }
        #expect(seen.withLock { $0 } == [.drawing(done: 0, of: 3), .drawing(done: 1, of: 3), .drawing(done: 2, of: 3), .ready])
        #expect(queue.started.withLock { $0.count } == 1)
        let key = job.key.value
        for layer in job.key.layers {
            #expect([0, 1, 3].allSatisfy { store.hasChunk(key, layer, chunk: $0) })
            #expect(![2, 4].contains { store.hasChunk(key, layer, chunk: $0) }, "chunks without a beat are not drawn")
            for frame in [0, 9, 40, 59, 99, 110, 119] { #expect(store.frame(key, layer, frame) == .empty, "\(layer) \(frame) is outside the beats") }
            #expect(store.frame(key, layer, 70) == nil)
        }
        let direct = try await SceneSession.open(job.spec, helper: ScenesFixture.helper())
        var compared = 0, drawn = 0
        for frame in [10, 24, 39, 100, 109] {
            let wanted = [buffer(), buffer()]
            try await direct.render(frame: frame, layers: job.key.layers, into: wanted)
            for (layer, want) in zip(job.key.layers, wanted) {
                let got = buffer()
                #expect(store.decode(key, layer, frame, into: got))
                let bytes = packed(got)
                #expect(bytes == packed(want), "\(layer) \(frame)")
                compared += 1
                if bytes.contains(where: { $0 != 0 }) { drawn += 1 }
            }
        }
        await direct.close()
        #expect(compared == 10 && drawn >= 6, "frames really show something: \(drawn) of \(compared)")
        // Drawn already: nothing starts.
        seen.withLock { $0 = [] }
        try await queue.draw(job) { p in seen.withLock { $0.append(p) } }
        #expect(seen.withLock { $0 } == [.ready] && queue.started.withLock { $0.count } == 1)
    }

    /// The graphics page at full size: the cache gives its three layers back exactly, and how fast a layer reads and how
    /// much room it takes, with LZFSE (the store's codec) and LZ4.
    @Test func graphicsLayersReadBackAndHowFast() async throws {
        let cache = ScenesFixture.temporary("cache")
        let store = SceneFrameStore(cache: cache), lz4 = SceneFrameStore(cache: ScenesFixture.temporary("lz4"), codec: .lz4)
        #expect(store.codec == .lzfse)
        let queue = SceneDrawQueue(store: store, helper: { try ScenesFixture.helper() })
        let layers: [SceneLayer] = [.under, .behind, .front]
        // Frames 330…359: the chart draws itself behind a word, a camera move, sparks.
        let job = try Self.job("graphics", frames: [330..<360], count: 844, layers: layers)
        let started = Date()
        try await queue.draw(job, views: 2)
        let drawSeconds = Date().timeIntervalSince(started)
        let key = job.key.value
        let direct = try await SceneSession.open(job.spec, helper: ScenesFixture.helper())
        for frame in [330, 345, 359] {
            let wanted = layers.map { _ in buffer() }
            try await direct.render(frame: frame, layers: layers, into: wanted)
            for (layer, want) in zip(layers, wanted) {
                let got = buffer()
                #expect(store.decode(key, layer, frame, into: got) && packed(got) == packed(want), "\(layer) \(frame)")
            }
        }
        await direct.close()
        // The same frames with LZ4.
        for layer in layers {
            var encoded: [SceneFrameChunk.Encoded] = []
            for frame in 330..<360 {
                let b = buffer()
                #expect(store.decode(key, layer, frame, into: b))
                encoded.append(try lz4.encode(b))
            }
            try lz4.write(key, layer, chunk: 11, width: 1080, height: 1920, encoded: encoded)
        }
        var lines: [String] = []
        for (name, s) in [("lzfse", store), ("lz4", lz4)] {
            var times: [Double] = [], unpack: [Double] = [], cold: [Double] = []
            for layer in layers {
                let fresh = SceneFrameStore(cache: s.root.deletingLastPathComponent(), codec: s.codec)
                let b = buffer()
                var t = Date()
                _ = fresh.decode(key, layer, 330, into: b)
                cold.append(Date().timeIntervalSince(t) * 1000)
                for frame in 330..<360 {
                    t = Date()
                    _ = s.decode(key, layer, frame, into: b)
                    times.append(Date().timeIntervalSince(t) * 1000)
                    t = Date()
                    _ = s.frame(key, layer, frame)
                    unpack.append(Date().timeIntervalSince(t) * 1000)
                }
            }
            let sizes = layers.map { layer in
                String(format: "%@ %.1f", layer.rawValue, Double((try? FileManager.default.attributesOfItem(atPath: s.file(key, layer, chunk: 11).path)[.size] as? Int) ?? 0) / 1_048_576)
            }
            lines.append(String(format: "%@: a layer reads in %.2f ms (median; unpacking alone %.2f; max %.2f; first read of a file %.2f); MB for 30 frames: %@",
                                name, median(times), median(unpack), times.max() ?? 0, median(cold), sizes.joined(separator: ", ")))
        }
        print("graphics at 1080x1920, 30 frames, 3 layers, drawn in \(String(format: "%.1f", drawSeconds)) s; load \(Self.load())")
        for line in lines { print(line) }
    }

    /// A crashed helper is started once more and the drawing goes on; a second crash is an error, and what was drawn stays.
    @Test func aCrashedHelperIsStartedOnceMore() async throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary("cache"))
        for crashes in [1, 2] {
            let queue = SceneDrawQueue(store: store, helper: { try ScenesFixture.helper() })
            // Other data for each run, so each has its own key.
            var object = try JSONSerialization.jsonObject(with: ScenesFixture.data("good")) as! [String: Any]
            object["run"] = crashes
            let job = try Self.job("good", data: ScenesFixture.json(object), width: 540, height: 960, frames: [0..<150], count: 150)
            let killed = Mutex<[Int32]>([])
            let progress: @Sendable (SceneDrawProgress) -> Void = { p in
                guard case .drawing(let done, _) = p, done >= 1, done <= crashes else { return }
                // Only the helper this test's queue started, by its number.
                guard let pid = queue.started.withLock({ $0.last }), !killed.withLock({ $0.contains(pid) }) else { return }
                killed.withLock { $0.append(pid) }
                kill(pid, SIGKILL)
            }
            if crashes == 1 {
                try await queue.draw(job, views: 1, progress: progress)
                #expect(queue.started.withLock { $0.count } == 2)
                #expect(queue.missing(job).isEmpty)
            } else {
                do {
                    try await queue.draw(job, views: 1, progress: progress)
                    Issue.record("a second crash should stop the drawing")
                } catch let error as SceneError {
                    guard case .helperCrashed = error else { Issue.record("wrong error: \(error)"); continue }
                    #expect(error.description.hasPrefix("The scene helper ended unexpectedly"), "\(error)")
                }
                #expect(queue.started.withLock { $0.count } == 2)
                #expect(queue.missing(job) == [2, 3, 4], "the two chunks drawn stay")
            }
            for pid in queue.started.withLock({ $0 }) { #expect(!alive(pid), "helper \(pid) still runs") }
        }
    }

    /// A page that breaks a limit stops the drawing with the reason in plain words, and is not started again.
    @Test func aPageThatBreaksALimitStopsTheDrawing() async throws {
        let store = SceneFrameStore(cache: ScenesFixture.temporary("cache"))
        let queue = SceneDrawQueue(store: store, helper: { try ScenesFixture.helper() })
        let job = try Self.job("runaway", data: ScenesFixture.json(["mode": "loop"]), frames: [3..<6], count: 10, layers: [.front])
        // The queue asks for two frames ahead, so the stop may come at any frame of the beat.
        await #expect { try await queue.draw(job, views: 1) } throws: { error in
            guard let error = error as? SceneError, case .seekTimeout(let frame, 1) = error, (3..<6).contains(frame) else { return false }
            return error.isLimit && error.description == "At frame \(frame), seek used more than 1 s of processor time. VoxClip stopped the page."
        }
        #expect(queue.started.withLock { $0.count } == 1)
        #expect(!store.hasChunk(job.key.value, .front, chunk: 0))
        for pid in queue.started.withLock({ $0 }) { #expect(!alive(pid)) }
    }

    static func load() -> String {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) == 3 ? loads.map { String(format: "%.0f", $0) }.joined(separator: " ") : "?"
    }
}
