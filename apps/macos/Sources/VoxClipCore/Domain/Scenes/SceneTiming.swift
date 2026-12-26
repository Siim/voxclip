import Foundation

/// One beat's place on the clip's rendered time (or, in a `SceneGroup`, on the group's own).
public struct SceneBeatTime: Sendable, Equatable {
    public let id: String
    /// Rendered seconds, half open: the beat shows from `start` up to, not including, `end`.
    public let start: Double
    public let end: Double
    public init(id: String, start: Double, end: Double) { self.id = id; self.start = start; self.end = end }
}

/// A group of beats as a small scene of its own (`SceneTiming.groups`).
public struct SceneGroup: Sendable, Equatable {
    /// The clip's rendered frames the group shows.
    public let frames: Range<Int>
    /// The group's beats, in the scene's order, in seconds from the group's first frame.
    public let beats: [SceneBeatTime]
    /// The page's data for the group, as compact JSON (`SceneTiming.encoded`).
    public let data: Data
    public init(frames: Range<Int>, beats: [SceneBeatTime], data: Data) { self.frames = frames; self.beats = beats; self.data = data }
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

    /// The groups a scene is drawn in (look change 1): beats that overlap or touch, each drawn as a small scene of its
    /// own from its own frame 0. A beat sits on the picture grid: it starts at its first shown frame and ends after its
    /// last. A group's data is the variant for `shape` with only the group's beats in `beats`, their `start` and `end`
    /// counted from the group's first frame (whole frames divided by `fps`), and everything that isn't a beat as it is.
    /// Nothing in it says where the group lies in the clip, so a cut elsewhere leaves it, and its drawing, as it was.
    /// Nil when the scene has no data for `shape`.
    public static func groups(_ scene: ProjectScene, shape: ClipShape, beats: [SceneBeatTime], fps: Double, frameCount: Int) -> [SceneGroup]? {
        guard case .object(let variant) = scene.variant(for: shape), fps > 0 else { return nil }
        return clusters(beats, fps: fps, frameCount: frameCount).compactMap { cluster -> SceneGroup? in
            let first = cluster.frames.lowerBound
            let local = Dictionary(cluster.members.map { member in
                (member.id, SceneBeatTime(id: member.id, start: Double(member.frames.lowerBound - first) / fps,
                                          end: Double(member.frames.upperBound - first) / fps))
            }, uniquingKeysWith: { a, _ in a })
            var data = variant
            if case .array(let entries) = variant["beats"] {
                data["beats"] = .array(entries.compactMap { entry -> JSONValue? in
                    guard case .object(var fields) = entry, case .string(let id) = fields["id"], let time = local[id] else { return nil }
                    fields["start"] = .number(time.start); fields["end"] = .number(time.end)
                    return .object(fields)
                })
            }
            guard let bytes = try? encoded(.object(data)) else { return nil }
            return SceneGroup(frames: cluster.frames, beats: beats.compactMap { local[$0.id] }, data: bytes)
        }
    }

    /// Beats on the picture grid, merged where they overlap or touch, in frame order.
    static func clusters(_ beats: [SceneBeatTime], fps: Double, frameCount: Int) -> [(frames: Range<Int>, members: [(id: String, frames: Range<Int>)])] {
        guard fps > 0, frameCount > 0 else { return [] }
        let placed = beats.enumerated().compactMap { index, beat -> (index: Int, id: String, frames: Range<Int>)? in
            let lower = max(0, Int((beat.start * fps - 1e-9).rounded(.up)))
            let upper = min(frameCount, Int((beat.end * fps - 1e-9).rounded(.up)))
            return lower < upper ? (index, beat.id, lower..<upper) : nil
        }.sorted { ($0.frames.lowerBound, $0.index) < ($1.frames.lowerBound, $1.index) }
        var merged: [(frames: Range<Int>, members: [(id: String, frames: Range<Int>)])] = []
        for beat in placed {
            if let last = merged.last, beat.frames.lowerBound <= last.frames.upperBound {
                merged[merged.count - 1] = (last.frames.lowerBound..<max(last.frames.upperBound, beat.frames.upperBound), last.members + [(beat.id, beat.frames)])
            } else { merged.append((beat.frames, [(beat.id, beat.frames)])) }
        }
        return merged
    }

    /// The data as the page gets it: compact JSON with sorted keys, the same bytes for the same data.
    public static func encoded(_ data: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(data)
    }

    /// The frames that show a beat at `fps`: frame `n` shows time `n / fps`, inside a beat when `start ≤ t < end`.
    /// Merged, in order: the groups' frames. Every other frame is empty by contract (scenes.md §6: nothing shows between beats).
    public static func frames(_ beats: [SceneBeatTime], fps: Double, frameCount: Int) -> [Range<Int>] {
        clusters(beats, fps: fps, frameCount: frameCount).map(\.frames)
    }

    /// The frame count of a clip: rendered seconds at `fps`, rounded as the export rounds its frame limit.
    public static func frameCount(duration: Double, fps: Double) -> Int { max(0, Int((duration * fps).rounded())) }

}
