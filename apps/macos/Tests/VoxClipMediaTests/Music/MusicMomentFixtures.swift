import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

/// Projects for music placement tests: the shared music project with `seconds` of source, a word every half second
/// (w1 at 0 s), and one clip "clip" of `parts` (word indices, in playing order; two or more make a story clip, one is a
/// plain clip of that range) with `cut` words removed, its speed and timed speeds. Everything the placer reads comes from the app's own project code.
enum MusicMomentProject {
    static let id = "5b7e0f7a-3c1d-4b8e-9a51-2f6d0c8e4a11"
    static let clip = "clip"

    static func make(seconds: Double, rate: Int = 48_000, parts: [ClosedRange<Int>]? = nil, cut: [Int] = [], speed: Double = 1,
                     timedSpeeds: [(start: Double, end: Double, rate: Double)] = []) throws -> Project {
        var input = try #require(JSONSerialization.jsonObject(with: FixtureLoader.data("fixtures/music/music-project.voxclip")) as? [String: Any])
        let count = max(1, Int(seconds / 0.5))
        var media = try #require(input["media"] as? [String: Any]), source = try #require(media["source"] as? [String: Any])
        source["durationSeconds"] = seconds
        source["audio"] = ["sampleRate": rate, "channels": 1]
        media["source"] = source
        input["media"] = media
        var transcript = try #require(input["transcript"] as? [String: Any])
        transcript["words"] = (0..<count).map { index -> [String: Any] in
            let start = Double(index) * 0.5, end = index == count - 1 ? seconds : start + 0.5
            return ["id": "w\(index + 1)", "text": "word\(index + 1)", "kind": "word", "start": start, "end": end, "rawStart": start,
                    "rawEnd": end, "conf": 0.99, "speaker": NSNull(), "timing": "native"]
        }
        input["transcript"] = transcript
        let playing = parts ?? [0...(count - 1)]
        var clip: [String: Any] = ["id": Self.clip, "startWordId": "w\((playing.map(\.lowerBound).min() ?? 0) + 1)",
                                   "endWordId": "w\((playing.map(\.upperBound).max() ?? 0) + 1)", "title": "Test clip", "origin": "manual",
                                   "aiResultId": NSNull(), "aiClipIndex": NSNull(), "selected": true]
        if playing.count > 1 {
            clip["kind"] = "story"
            clip["parts"] = playing.enumerated().map { index, range in
                ["id": "part-\(index + 1)", "startWordId": "w\(range.lowerBound + 1)", "endWordId": "w\(range.upperBound + 1)"]
            }
        }
        var edits = try #require(input["edits"] as? [String: Any])
        edits["clips"] = [clip]
        edits["activeClipId"] = Self.clip
        edits["corrections"] = [String: String]()
        edits["cutWordIds"] = cut.map { "w\($0 + 1)" }
        input["edits"] = edits
        input.removeValue(forKey: "music")
        input["schemaVersion"] = TimelineEditFields.version
        var project = try ProjectJSON.decode(JSONSerialization.data(withJSONObject: input))
        if speed != 1 { project.clipControls = [ProjectClipControls(clipId: Self.clip, speed: speed)] }
        project.clipEffects = timedSpeeds.enumerated().map { index, span in
            ClipEffect(id: "fx-speed-\(index + 1)", clipId: Self.clip, kind: .speedForPart, start: span.start, end: span.end, rate: span.rate)
        }
        return project
    }

    /// A track entry of the project for measured `facts`.
    static func track(_ facts: MusicFacts, id: String = "music-track", name: String = "music-test") -> ProjectMusic {
        ProjectMusic(id: id, clipId: Self.clip, asset: MusicAsset(file: "\(Self.id)/\(name).wav", sha256: facts.sha256,
                                                                  durationSeconds: Double(facts.frames) / MusicBedLayout.rate),
                     source: .file, title: "Test track", license: .own, gainDb: -20, ducking: true, startOffsetSeconds: 0)
    }

    static func with(_ music: ProjectMusic?, in project: Project) throws -> Project {
        guard let music else { return project }
        return try MusicProject.setting(music, clipId: Self.clip, in: project)
    }
}

/// What the renderer's own plan and mix (`MusicBedPlan`, which `MusicBedRenderer.stage` writes) play of one track frame:
/// the bed is mixed from a track whose left channel tells each frame's position and whose right channel is 1, and again
/// with the two channels of `trackFrame` swapped. The two beds differ exactly where that frame plays, by its passage's own
/// factor; nothing here knows a rule of the mix.
enum MusicMomentRender {
    private final class Tracks: @unchecked Sendable {
        let lock = NSLock()
        var made: [Int: [Float]] = [:]
    }
    private static let tracks = Tracks()

    /// Interleaved stereo, left = position / 2^24 (exact below 2^24 frames), right = 1; made once per length.
    static func positionTrack(frames: Int) -> [Float] {
        tracks.lock.lock()
        defer { tracks.lock.unlock() }
        if let track = tracks.made[frames] { return track }
        var track = [Float](repeating: 1, count: 2 * frames)
        for index in 0..<frames { track[2 * index] = Float(index) / 16_777_216 }
        tracks.made[frames] = track
        return track
    }

    struct Heard: Equatable {
        let frame: Int
        /// The passage's own gain there against the bed's level.
        let gainDb: Double
    }

    /// The bed frames within `radius` of `outputFrame` where `trackFrame` plays.
    static func heard(_ entry: ProjectMusic, clock: MusicBedClock, track: [Float], trackFrame: Int, near outputFrame: Int,
                      radius: Int = 1) throws -> [Heard] {
        let plan = try #require(MusicBedPlan(track: track, speech: [], entry: entry, outputFrames: clock.outputFrames,
                                             rate: MusicBedLayout.rate, mapTime: clock.time))
        var swapped = track
        swapped.swapAt(2 * trackFrame, 2 * trackFrame + 1)
        let from = max(0, outputFrame - radius), to = min(clock.outputFrames, outputFrame + radius + 1)
        guard from < to else { return [] }
        let plain = plan.mix(track, from: from, count: to - from), other = plan.mix(swapped, from: from, count: to - from)
        let bed = pow(10, plan.bedGainDb / 20), lift = 1 - Double(track[2 * trackFrame])
        return (0..<(to - from)).compactMap { index in
            let difference = Double(plain[2 * index + 1]) - Double(other[2 * index + 1])
            guard difference != 0 else { return nil }
            return Heard(frame: from + index, gainDb: 20 * log10(abs(difference) / lift / bed))
        }
    }

    /// Bed frames where the renderer plays nothing of a track of ones, `entry`'s fades, gains and volume points left out.
    static func silentFrames(_ entry: ProjectMusic, clock: MusicBedClock, trackFrames: Int) throws -> Int {
        var flat = entry
        flat.fadeInSeconds = 0
        flat.fadeOutSeconds = 0
        flat.segments = entry.segments?.map { segment in
            var segment = segment
            segment.gainDb = 0; segment.gainPoints = nil; segment.fadeInSeconds = 0; segment.fadeOutSeconds = 0
            return segment
        }
        let ones = [Float](repeating: 1, count: 2 * trackFrames)
        let plan = try #require(MusicBedPlan(track: ones, speech: [], entry: flat, outputFrames: clock.outputFrames,
                                             rate: MusicBedLayout.rate, mapTime: clock.time))
        let bed = plan.mix(ones, from: 0, count: clock.outputFrames)
        return (0..<clock.outputFrames).filter { bed[2 * $0 + 1] == 0 }.count
    }
}
