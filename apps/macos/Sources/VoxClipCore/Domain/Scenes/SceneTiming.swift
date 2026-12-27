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
    /// (`ProjectClock.build(project).words`); `cut` the words cut by hand, which never count, even where a cut edge keeps
    /// a few milliseconds of one (review 4b, 9); `duration` is the clip's rendered length. A word plays only where the clip
    /// plays a sample of it: a trim or a cut between two touching words can keep a sliver of one in seconds that the
    /// sample grid doesn't (second review, D), and both its ends then map to the same sample. A beat is left out when its
    /// first or last word is unknown, when none of its words plays, or when less than one frame of it is left. Each word
    /// is placed once, however many beats name it.
    public static func beats(_ scene: ProjectScene, words: [Word], cut: Set<String> = [], timeline: RenderTimeline, speed: ClipSpeedTiming,
                             duration: Double, fps: Double) -> [SceneBeatTime] {
        let index = Dictionary(words.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = merged(TimelinePieces(timeline).pieces.map(\.source))
        var placed: [Int: (start: Double, end: Double)?] = [:]
        func rendered(_ i: Int) -> (start: Double, end: Double)? {
            if let known = placed[i] { return known }
            let result = place(words[i], cut: cut, kept: kept, timeline: timeline, speed: speed)
            placed[i] = result
            return result
        }
        return scene.beats.compactMap { beat -> SceneBeatTime? in
            guard let first = index[beat.firstWordId], let last = index[beat.lastWordId], first <= last else { return nil }
            // Story parts may play words out of order: the beat runs from its earliest kept word to its latest.
            var start = Double.infinity, end = -Double.infinity
            for i in first...last { if let time = rendered(i) { start = min(start, time.start); end = max(end, time.end) } }
            guard start.isFinite else { return nil }
            let s = max(0, min(duration, start + beat.startOffset)), e = max(0, min(duration, end + beat.endOffset))
            guard fps > 0, e - s >= 1 / fps - 1e-9 else { return nil }
            return SceneBeatTime(id: beat.id, start: s, end: e)
        }
    }

    /// The beats of `clipID`'s scene as a render of the clip places them, with the clip's speed timing: the timeline's
    /// items and `voxclip-cli scene check` use the same beats the render draws. Nil when the clip has no timeline.
    public static func beats(of scene: ProjectScene, in project: Project, clipID: String, fps: Double) -> (beats: [SceneBeatTime], speed: ClipSpeedTiming)? {
        guard let timeline = try? RenderCallerInputs.timeline(project: project, clipID: clipID) else { return nil }
        let speed = ClipSpeedTiming(clip: clipID, in: project, timeline: timeline)
        let beats = beats(scene, words: words(of: project), cut: Set(project.edits.cutWordIds), timeline: timeline, speed: speed,
                          duration: speed.rendered(timeline.duration), fps: fps)
        return (beats, speed)
    }

    /// Where `word` plays on the clip's rendered time, or nil when it doesn't: the rule a beat's words follow. A sound placed
    /// at a word (`voxclip-cli sound add`) follows it too.
    public static func place(_ word: Word, cut: Set<String>, timeline: RenderTimeline, speed: ClipSpeedTiming) -> (start: Double, end: Double)? {
        place(word, cut: cut, kept: merged(TimelinePieces(timeline).pieces.map(\.source)), timeline: timeline, speed: speed)
    }

    static func place(_ word: Word, cut: Set<String>, kept: [Range<Double>], timeline: RenderTimeline,
                      speed: ClipSpeedTiming) -> (start: Double, end: Double)? {
        guard word.end > word.start, !cut.contains(word.id), plays(word, in: kept) else { return nil }
        let start = timeline.mapTime(word.start), end = timeline.mapEndTime(word.end)
        return start != end ? (speed.rendered(start), speed.rendered(end)) : nil
    }

    /// Source ranges sorted and merged where they overlap or touch.
    static func merged(_ ranges: [Range<Double>]) -> [Range<Double>] {
        var result: [Range<Double>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { result.append(range) }
        }
        return result
    }

    /// Whether any of `word` plays: a sorted, merged range overlaps it (binary search).
    static func plays(_ word: Word, in kept: [Range<Double>]) -> Bool {
        var lower = 0, upper = kept.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if kept[middle].upperBound <= word.start { lower = middle + 1 } else { upper = middle }
        }
        return lower < kept.count && kept[lower].lowerBound < word.end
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

}
