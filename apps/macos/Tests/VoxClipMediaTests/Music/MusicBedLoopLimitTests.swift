import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

/// Loops of a short track (doc/spec/music.md §4). Preview and export play every saved bed as on main, whatever the track:
/// the renderer never refuses one for its loops (review 3, finding 1). Only a placement counts a bed's pieces before it
/// lays the bed out to check it, exactly as the layout makes them, each segment from its own start and rounded up, and
/// refuses above `MusicMomentCheck.maximumPieces`.
struct MusicBedLoopLimitTests {
    private static let rate = 48_000.0

    private func entry(frames: Int, segments: [MusicSegment]? = nil) -> ProjectMusic {
        var entry = ProjectMusic(id: "music-a", clipId: MusicMomentProject.clip,
                                 asset: MusicAsset(file: "\(MusicMomentProject.id)/music-tiny.wav", sha256: String(repeating: "a", count: 64),
                                                   durationSeconds: Double(frames) / Self.rate),
                                 source: .file, title: "tiny", license: .own, gainDb: -20, ducking: false, startOffsetSeconds: 0)
        entry.segments = segments
        return entry
    }

    /// The review's project: eight looping segments of a 100 ms track, each as long as the take, anchored one to eight
    /// seconds before the end of a 32-minute take.
    private func lateLoops() -> ProjectMusic {
        entry(frames: 4_800, segments: (1...8).map {
            MusicSegment(id: "loop-\($0)", anchorSeconds: Double(1_920 - $0), lengthSeconds: 1_920, songFromSeconds: 0, loop: true,
                         gainDb: 0, fadeInSeconds: 0, fadeOutSeconds: 0, gainPoints: nil)
        })
    }

    private func made(_ pieces: MusicBedLayout.Pieces?) -> Int {
        switch pieces {
        case .loop(let loop)?: loop.count
        case .segments(let placements)?: placements.reduce(0) { $0 + $1.pieces.count }
        case nil: 0
        }
    }

    /// Saved beds the importer takes play through the renderer's own plan as on main: the review's project (693 pieces),
    /// a 10 ms track under 30 minutes (240 000) and a 4-frame track under a minute (960 000).
    @Test func savedBedsPlayWhateverTheTrack() {
        let late = MusicBedPlan(track: [Float](repeating: 0.25, count: 2 * 4_800), speech: [], entry: lateLoops(),
                                outputFrames: 1_920 * 48_000, rate: Self.rate)
        #expect(late?.segments?.reduce(0) { $0 + $1.pieces.count } == 693)
        let short = MusicBedPlan(track: [Float](repeating: 0.25, count: 2 * 480), speech: [], entry: entry(frames: 480),
                                 outputFrames: 1_800 * 48_000, rate: Self.rate)
        #expect(short?.pieces.count == 240_000)
        let tiny = MusicBedPlan(track: [Float](repeating: 0.25, count: 8), speech: [], entry: entry(frames: 4),
                                outputFrames: 60 * 48_000, rate: Self.rate)
        #expect(tiny?.pieces.count == 960_000)
    }

    /// The count is what the layout makes, never an estimate: 693 for the review's project (the first count charged
    /// every segment the whole take and said 204 800), 200 000 for a 480-frame track over 72 000 120 frames (it said
    /// 200 001), and the same number for 3 000 generated beds, whole or in segments, short tracks and anchors off the clip.
    @Test func theCountIsWhatTheLayoutMakes() {
        let identity: (Double) -> Double = { $0 }
        #expect(MusicBedLayout.pieceCount(lateLoops(), trackFrames: 4_800, outputFrames: 1_920 * 48_000, rate: Self.rate,
                                          mapTime: identity) == 693)
        #expect(MusicBedLayout.pieceCount(entry(frames: 480), trackFrames: 480, outputFrames: 72_000_120, rate: Self.rate,
                                          mapTime: identity) == 200_000)
        var random = MusicMomentRandomTests.Generator(state: 6)
        var mismatches = 0
        for index in 0..<3_000 {
            let trackFrames = random.chance(0.1) ? random.int(1...8) : random.int(4...30_000)
            let assetFrames = max(1, trackFrames + random.int(-3...3))
            let loops = random.int(1...60)
            let outputFrames = random.int(1...(trackFrames * loops))
            var bed = entry(frames: assetFrames)
            bed.startOffsetSeconds = random.range(0, Double(assetFrames) / Self.rate)
            if random.chance(0.6) {
                let seconds = Double(outputFrames) / Self.rate
                bed.segments = (0..<random.int(1...8)).map { segment in
                    MusicSegment(id: "s\(segment)", anchorSeconds: random.range(-0.5, seconds + 0.5),
                                 lengthSeconds: random.range(0.1, max(0.11, seconds * 1.5)),
                                 songFromSeconds: random.range(0, Double(assetFrames) * 1.1 / Self.rate), loop: random.chance(0.7),
                                 gainDb: 0, fadeInSeconds: 0, fadeOutSeconds: 0, gainPoints: nil)
                }
            }
            let speed = random.pick([1.0, 0.8, 1.25])
            let mapTime: (Double) -> Double = { $0 / speed }
            let counted = MusicBedLayout.pieceCount(bed, trackFrames: trackFrames, outputFrames: outputFrames, rate: Self.rate, mapTime: mapTime)
            let laid = made(MusicBedLayout.pieces(bed, trackFrames: trackFrames, outputFrames: outputFrames, rate: Self.rate, mapTime: mapTime))
            if counted != laid {
                mismatches += 1
                if mismatches <= 5 { Issue.record("case \(index): \(trackFrames) frames over \(outputFrames), counted \(counted), made \(laid)") }
            }
        }
        #expect(mismatches == 0)
    }

    /// A placement lays out the review's project (693 pieces) to check it, and refuses a 4-frame track under a minute
    /// (960 000) before making a piece; the renderer plays both.
    @Test func onlyAPlacementRefusesOverTheLimit() throws {
        let take = try MusicMomentProject.make(seconds: 1_920)
        let lateCheck = MusicMomentCheck(project: take, clipId: MusicMomentProject.clip,
                                         clock: try MusicBedClock.of(project: take, clipId: MusicMomentProject.clip),
                                         trackFrames: 4_800, outputFrame: 1_919 * 48_000, trackFrame: 100)
        switch lateCheck.pieces(lateLoops()) {
        case .success(let laid): #expect(made(laid.1) == 693)
        case .failure(let refusal): Issue.record("the review's project was refused: \(refusal.reason)")
        }
        let minute = try MusicMomentProject.make(seconds: 60)
        let tinyCheck = MusicMomentCheck(project: minute, clipId: MusicMomentProject.clip,
                                         clock: try MusicBedClock.of(project: minute, clipId: MusicMomentProject.clip),
                                         trackFrames: 4, outputFrame: 48_000, trackFrame: 1)
        switch tinyCheck.pieces(entry(frames: 4)) {
        case .success(let laid): Issue.record("a 4-frame loop under a minute was laid out: \(made(laid.1)) pieces")
        case .failure(let refusal): #expect(refusal.reason == "This track is too short to loop here.")
        }
    }
}
