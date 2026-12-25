import Foundation
import Testing
import VoxClipCore
@testable import VoxClipMedia

/// Speed audit F2 said the caption render pool deep-compares a whole 10,000-word layout on every frame. Measured here on a
/// 10,000-word layout passed as the pool receives it: each frame hands over the composition's stored layout, a copy whose
/// arrays share storage with the pool's cached entry, and Swift's array equality returns at once for shared storage.
@Suite(.offlineFixtures)
struct CaptionLayoutComparisonTests {
    private static func longLayout() async throws -> CaptionLayoutResult {
        struct Fixture: Decodable { var input: CaptionLayoutInput }
        let harness = try CaptionRenderHarness(shared: CaptionMediaFixtures.shared())
        let url = try #require(try CaptionMediaFixtures.urls().first { $0.lastPathComponent.hasSuffix("-portrait-en.json") })
        var input = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url)).input
        let seed = input.words
        try #require(!seed.isEmpty)
        let span = (seed.last?.end ?? 1) + 0.5
        input.words = (0..<10_000).map { index in
            var word = seed[index % seed.count]
            let shift = span * Double(index / seed.count)
            word.id = "w\(index)"; word.start += shift; word.end += shift
            return word
        }
        input.duration = (input.words.last?.end ?? 0) + 0.5
        return try await harness.layout(input)
    }

    @Test(.timeLimit(.minutes(5))) func aFramesLayoutComparesWithoutWalkingItsWords() async throws {
        var layout = try await Self.longLayout()
        try #require(layout.input.words.count == 10_000 && layout.words.count > 9_000)
        // A NaN time in the middle: equal only when the comparison never visits that word.
        layout.input.words[5_000].start = .nan
        let stored = layout          // the composition's instruction
        let cached = stored          // the pool's entry, kept from the first frame
        let frame = stored           // what a later frame passes
        #expect(cached == frame, "shared storage compares equal without visiting the words")
        var rebuilt = frame
        rebuilt.input.words = frame.input.words.map { $0 }
        #expect(!(cached == rebuilt), "the same words in new storage are walked, and stop at the NaN")
    }

    /// The pool looks for a frame's layout among its cached layouts newest first, so a frame compares one layout, its own,
    /// not every stale layout before it: same-size layouts left by corrections were walked word by word on every frame.
    @Test(.timeLimit(.minutes(5))) func thePoolComparesOnlyTheFramesOwnLayout() async throws {
        let layout = try await Self.longLayout()
        let pool = CaptionRenderPool(shared: try CaptionMediaFixtures.shared())
        let width = layout.input.frame.width
        for index in 0..<7 {
            var stale = layout
            stale.input.words[9_999].text += " \(index)"
            _ = try pool.band(stale, time: 1, width: width, reduceMotion: false)
        }
        _ = try pool.band(layout, time: 1, width: width, reduceMotion: false)
        let before = pool.statistics.layoutComparisons
        for frame in 0..<10 { _ = try pool.band(layout, time: 1 + Double(frame) / 30, width: width, reduceMotion: false) }
        #expect(pool.statistics.layoutComparisons - before == 10, "compared \(pool.statistics.layoutComparisons - before) layouts for 10 frames")
    }

    /// Not an assertion: what the pool's oldest-first scan costs per frame in this build, with the frame's layout behind
    /// seven stale layouts of the same size that differ only in their last word (the worst case: a correction near the
    /// end, seven times over).
    @Test(.timeLimit(.minutes(5))) func measureThePoolScan() async throws {
        let layout = try await Self.longLayout()
        var entries: [CaptionLayoutResult] = (0..<7).map { index in
            var stale = layout
            stale.input.words[9_999].text += " \(index)"
            return stale
        }
        entries.append(layout)
        let frame = layout
        let clock = ContinuousClock()
        let rounds = 200
        var found = 0
        let oldestFirst = clock.measure { for _ in 0..<rounds { found += entries.firstIndex { $0 == frame } ?? 0 } }
        let newestFirst = clock.measure { for _ in 0..<rounds { found += entries.lastIndex { $0 == frame } ?? 0 } }
        let same = clock.measure { for _ in 0..<rounds { found += entries[7] == frame ? 1 : 0 } }
        #expect(found == rounds * 7 * 2 + rounds)
        print("F2 pool scan per frame: oldest first \(oldestFirst / rounds), newest first \(newestFirst / rounds), the frame's own entry \(same / rounds)")
    }
}
