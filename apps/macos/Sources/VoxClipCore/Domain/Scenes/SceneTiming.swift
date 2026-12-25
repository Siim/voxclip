import Foundation

/// One beat's place on the clip's rendered time: the seconds VoxClip hands the page.
public struct SceneBeatTime: Sendable, Equatable {
    public let id: String
    /// Rendered seconds, half open: the beat shows from `start` up to, not including, `end`.
    public let start: Double
    public let end: Double
    public init(id: String, start: Double, end: Double) { self.id = id; self.start = start; self.end = end }
}

/// Times follow words (scene plan decision 6, editing.md §10.9): a beat's start and end come from its words' places on the
/// clip's rendered time, speed changes included, through the same calls that place titles and the creator's own pictures
/// (`RenderTimeline.mapTime`, `mapEndTime`, `ClipSpeedTiming.rendered`). A cut before a beat moves it, a cut inside
/// shortens it, and a beat whose words are all cut is gone until they return. No second clock.
public enum SceneTiming {
    /// A word as the clock knows it: its id and source seconds.
    public struct Word: Sendable, Equatable {
        public let id: String
        public let start: Double
        public let end: Double
        public init(id: String, start: Double, end: Double) { self.id = id; self.start = start; self.end = end }
    }

    /// The beats that play, in the scene's order, with rendered seconds. `words` are the project clock's words in order
    /// (`ProjectClock.build(project).words`); `duration` is the clip's rendered length. A beat is left out when its first
    /// or last word is unknown, when none of its words plays, or when less than one frame of it is left.
    public static func beats(_ scene: ProjectScene, words: [Word], timeline: RenderTimeline, speed: ClipSpeedTiming,
                             duration: Double, fps: Double) -> [SceneBeatTime] {
        let index = Dictionary(words.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pieces = TimelinePieces(timeline).pieces
        func plays(_ word: Word) -> Bool {
            word.end > word.start && pieces.contains { $0.source.lowerBound < word.end && word.start < $0.source.upperBound }
        }
        return scene.beats.compactMap { beat -> SceneBeatTime? in
            guard let first = index[beat.firstWordId], let last = index[beat.lastWordId], first <= last else { return nil }
            let kept = words[first...last].filter(plays)
            guard !kept.isEmpty else { return nil }
            // Story parts may play words out of order: the beat runs from its earliest kept word to its latest.
            let start = kept.map { speed.rendered(timeline.mapTime($0.start)) }.min()! + beat.startOffset
            let end = kept.map { speed.rendered(timeline.mapEndTime($0.end)) }.max()! + beat.endOffset
            let s = max(0, min(duration, start)), e = max(0, min(duration, end))
            guard fps > 0, e - s >= 1 / fps - 1e-9 else { return nil }
            return SceneBeatTime(id: beat.id, start: s, end: e)
        }
    }

    /// The project clock's words for `beats(_:...)`.
    public static func words(of project: Project) -> [Word] {
        ProjectClock.build(project).words.map { Word(id: $0.id, start: $0.start, end: $0.end) }
    }

    /// The page's data for `shape` with each playing beat's `start` and `end` written in (rounded to the microsecond, so
    /// the key doesn't follow noise), and the entries of beats that don't play left out. Entries of `beats` whose id no
    /// scene beat names stay as they are. Nil when the scene has no data for `shape`.
    public static func data(_ scene: ProjectScene, shape: ClipShape, beats: [SceneBeatTime]) -> JSONValue? {
        guard case .object(var data) = scene.variant(for: shape) else { return nil }
        let anchored = Set(scene.beats.map(\.id))
        let times = Dictionary(beats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if case .array(let entries) = data["beats"] {
            data["beats"] = .array(entries.compactMap { entry in
                guard case .object(var fields) = entry, case .string(let id) = fields["id"], anchored.contains(id) else { return entry }
                guard let time = times[id] else { return nil }
                fields["start"] = .number(micro(time.start)); fields["end"] = .number(micro(time.end))
                return .object(fields)
            })
        }
        return .object(data)
    }

    /// The data as the page gets it: compact JSON with sorted keys, the same bytes for the same data.
    public static func encoded(_ data: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(data)
    }

    /// The frames that show a beat at `fps`: frame `n` shows time `n / fps`, inside a beat when `start ≤ t < end`.
    /// Merged, in order. Every other frame is empty by contract (scenes.md §6: nothing shows between beats).
    public static func frames(_ beats: [SceneBeatTime], fps: Double, frameCount: Int) -> [Range<Int>] {
        guard fps > 0, frameCount > 0 else { return [] }
        let ranges = beats.compactMap { beat -> Range<Int>? in
            let lower = max(0, Int((beat.start * fps - 1e-9).rounded(.up)))
            let upper = min(frameCount, Int((beat.end * fps - 1e-9).rounded(.up)))
            return lower < upper ? lower..<upper : nil
        }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound { merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound) }
            else { merged.append(range) }
        }
        return merged
    }

    /// The frame count of a clip: rendered seconds at `fps`, rounded as the export rounds its frame limit.
    public static func frameCount(duration: Double, fps: Double) -> Int { max(0, Int((duration * fps).rounded())) }

    static func micro(_ seconds: Double) -> Double { (seconds * 1_000_000).rounded() / 1_000_000 }
}
