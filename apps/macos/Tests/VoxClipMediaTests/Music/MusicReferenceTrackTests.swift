import CryptoKit
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia

/// The reference clip's track again, through the app's reader and placer (planning runs/reference.txt): with
/// VOXCLIP_MUSIC_REFERENCE naming a music file, measures it, prints the drop and the bars, and places the reference's
/// literal 10.02 s and the detected drop on clip 10.17 s of a 26.533 s clip, each rendered by the renderer's own plan.
/// The file is only read; nothing is played. Without the variable the test does nothing.
@Suite(.serialized, .offlineFixtures) struct MusicReferenceTrackTests {
    @Test(.timeLimit(.minutes(5))) func referenceTrackKeepsItsDropBarsAndPlacement() async throws {
        guard let path = ProcessInfo.processInfo.environment["VOXCLIP_MUSIC_REFERENCE"], !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        let digest = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        let facts = try await MusicFactsReader.facts(of: url, sha256: digest)
        let drop = try #require(facts.moments.filter { $0.kind == .drop }.max { $0.strengthDb < $1.strengthDb })
        print(String(format: "music-reference drop %.3f s (%+.0f ms against 10.02)", drop.seconds, (drop.seconds - 10.02) * 1000))
        let main = facts.beat.mainSection.map { facts.beat.sections[$0] }
        print("music-reference bar \(main?.barSeconds ?? 0) s from \(main?.barSource?.rawValue ?? "none") at \(main?.barDropSeconds ?? 0) s, confidence \(main?.barConfidence ?? 0); bars around: "
              + facts.beat.bars.filter { (7...21).contains($0.startSeconds) }.map { String(format: "%.3f (%.3f s)", $0.startSeconds, $0.seconds) }.joined(separator: ", "))
        print("music-reference \(facts.beat.bpm ?? 0) BPM, \(facts.beat.state.rawValue) \(facts.beat.confidence), \(facts.frames) frames, silences \(facts.silences.count)")
        let project = try MusicMomentProject.make(seconds: 26.533)
        var track = MusicMomentProject.track(facts)
        track.asset.durationSeconds = Double(facts.frames) / 48_000
        for point in [10.02, drop.seconds] {
            let request = MusicMomentRequest(trackSeconds: point, clipSeconds: 10.17)
            let placement = MusicPlacer.place(request, track: track, facts: facts, project: project, clipId: MusicMomentProject.clip)
            print("music-reference \(placement.quality.rawValue): \(placement.text)")
            for segment in placement.entry?.segments ?? [] {
                print(String(format: "music-reference   %@ anchor %.3f, %.6f s from track %.3f, fades %.2f/%.2f, %d gain points", segment.id,
                             segment.anchorSeconds, segment.lengthSeconds, segment.songFromSeconds, segment.fadeInSeconds, segment.fadeOutSeconds,
                             segment.gainPoints?.count ?? 0))
            }
            #expect(placement.quality == .exact)
            if placement.quality == .exact {
                let heard = try MusicPlacementTests().heard(placement, request, facts, project: project)
                print("music-reference   rendered: track frame \(Int((point * 48_000).rounded())) plays at bed frame \(heard.frame), \(String(format: "%.2f", heard.gainDb)) dB")
            }
        }
    }
}
