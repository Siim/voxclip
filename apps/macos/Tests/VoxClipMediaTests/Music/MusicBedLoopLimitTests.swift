import Foundation
import Testing
import VoxClipCore
@testable import VoxClipMedia

/// Decision 6 of package 6b: a track of a few frames looped under a long clip. The renderer's loop advances by the
/// track's length less its crossfade, so a 4-frame track made a piece every 3 frames: 960 000 pieces for a minute, and
/// 28.8 million (about 1.15 GB) for 30 minutes, before a sample was mixed. The loops are counted first now; above
/// `MusicBedLayout.maximumLoopPieces` the bed is refused as too short to use.
struct MusicBedLoopLimitTests {
    private func entry(frames: Int, segments: [MusicSegment]? = nil) -> ProjectMusic {
        var entry = ProjectMusic(id: "music-a", clipId: nil, asset: MusicAsset(file: "p/music-tiny.wav", sha256: String(repeating: "a", count: 64),
                                                                              durationSeconds: Double(frames) / 48_000),
                                 source: .file, title: "tiny", license: .own, gainDb: -20, ducking: false, startOffsetSeconds: 0)
        entry.segments = segments
        return entry
    }

    @Test func aFewFrameTrackIsCountedBeforeItLoops() {
        let tiny = [Float](repeating: 0.25, count: 8)
        let minute = 60 * 48_000
        let whole = entry(frames: 4)
        #expect(MusicBedLayout.loopPieceCount(whole, trackFrames: 4, outputFrames: minute, rate: 48_000) > MusicBedLayout.maximumLoopPieces)
        #expect(MusicBedPlan(track: tiny, speech: [], entry: whole, outputFrames: minute, rate: 48_000) == nil)
        let looping = entry(frames: 4, segments: (0..<8).map {
            MusicSegment(id: "loop-\($0)", anchorSeconds: 0, lengthSeconds: 1_800, songFromSeconds: 0, loop: true, gainDb: 0,
                         fadeInSeconds: 0, fadeOutSeconds: 0, gainPoints: nil)
        })
        #expect(MusicBedPlan(track: tiny, speech: [], entry: looping, outputFrames: minute, rate: 48_000) == nil)
    }

    /// A real short track still loops under a 30-minute clip, and the count is never below what the renderer makes.
    @Test func shortTracksStillLoopAndTheCountIsAnUpperBound() throws {
        for (frames, output) in [(48_000, 1_800 * 48_000), (4_800, 600 * 48_000), (60_000, 61_000), (7, 1_000), (96_000, 24_000)] {
            let whole = entry(frames: frames)
            let counted = MusicBedLayout.loopPieceCount(whole, trackFrames: frames, outputFrames: output, rate: 48_000)
            #expect(counted <= MusicBedLayout.maximumLoopPieces)
            let made = MusicMix.loopPieces(trackFrames: frames, offsetFrames: 0, outputFrames: output,
                                           crossfadeFrames: Int(MusicMix.loopCrossfadeSeconds * 48_000)).count
            #expect(made <= counted && made > 0, "\(frames) frames over \(output): made \(made), counted \(counted)")
        }
    }
}
