import CryptoKit
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia

/// A moment is promised only where the track sounds (doc/spec/music.md §9.4, review 3 finding 2). The random placement
/// test mixes a track that tells positions, so it cannot hear silence. Here real samples with gaps of digital zero are
/// written as PCM, measured by the reader, placed with no music and with the track already under the clip, decoded as
/// the renderer decodes them and mixed through its own plan: every frame an answer certifies must not be zero.
@Suite(.serialized, .offlineFixtures) struct MusicMomentHeardTests {
    static let rate = 48_000.0
    static let rules = MusicPlacementRules(fadeInSeconds: 0, fadeOutSeconds: 0, dipDb: nil, liftDb: nil)

    /// `frames` of a constant 0.2 (no zero crossing), digital zero over `gaps`.
    static func samples(frames: Int, gaps: [Range<Int>]) -> [Float] {
        var samples = [Float](repeating: 0.2, count: frames)
        for gap in gaps { for frame in gap.clamped(to: 0..<frames) { samples[frame] = 0 } }
        return samples
    }

    struct Measured {
        let facts: MusicFacts
        let decoded: [Float]
        let track: ProjectMusic
    }

    /// Written as a 48 kHz mono PCM16 WAV, measured by the reader and decoded by the renderer's own decoder.
    static func measure(_ samples: [Float], _ scratch: Scratch) async throws -> Measured {
        let url = scratch.file("gaps-\(samples.count).wav")
        try WAVFile.write(samples, to: url, channels: 1, encoding: .pcm16)
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        let facts = try await MusicFactsReader.facts(of: url, sha256: digest)
        let decoded = try await MusicBedRenderer.decodeStereo(url, upToSeconds: Double(samples.count) / rate + 1)
        var track = MusicMomentProject.track(facts)
        track.fadeInSeconds = 0
        track.fadeOutSeconds = 0
        return Measured(facts: facts, decoded: decoded, track: track)
    }

    struct Tally {
        var exact = 0, there = 0, refused = 0
    }

    /// Places each (track, clip) time on `project` with no music and with the track already playing it from the same
    /// offset, and mixes every answer that says it plays from the decoded samples at the frame it certifies: that frame
    /// is not zero, or, with `withinAFrame`, sound plays within the same 10 ms analysis frame of the track.
    static func certify(_ times: [(track: Double, clip: Double)], _ measured: Measured, project: Project,
                        withinAFrame: Bool = false) throws -> Tally {
        var tally = Tally()
        let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
        for (point, target) in times {
            var present = measured.track
            present.startOffsetSeconds = point - target
            let request = MusicMomentRequest(trackSeconds: point, clipSeconds: target, rules: rules)
            for current in [nil, present] {
                let placed = try MusicMomentProject.with(current, in: project)
                let answer = MusicPlacer.place(request, track: measured.track, facts: measured.facts, project: placed,
                                               clipId: MusicMomentProject.clip)
                switch answer.quality {
                case .failed: tally.refused += 1; continue
                case .exact: tally.exact += 1
                case .alreadyThere: tally.there += 1
                }
                let entry = try #require(answer.entry), landing = try #require(answer.landing)
                let applied = try MusicProject.setting(entry, clipId: MusicMomentProject.clip, in: project)
                let rendered = try #require(MusicRenderInput.resolve(project: applied, clipId: MusicMomentProject.clip,
                                                                     dataRoot: FileManager.default.temporaryDirectory)).entry
                let plan = try #require(MusicBedPlan(track: measured.decoded, speech: [], entry: rendered, outputFrames: clock.outputFrames,
                                                     rate: rate, mapTime: clock.time))
                let into = withinAFrame ? landing.trackFrame % 480 : 0
                let from = max(0, landing.outputFrame - into)
                let played = plan.mix(measured.decoded, from: from, count: withinAFrame ? min(480, clock.outputFrames - from) : 1)
                #expect(played.contains { $0 != 0 },
                        "track \(point) s at clip \(target) s: \(answer.quality) at output frame \(landing.outputFrame) (track frame \(landing.trackFrame)) plays only zeros")
            }
        }
        return tally
    }

    /// The review's track: 401 times 20 ms of sound and 40 ms of zeros, then sound to 30 s. Every gap counts, not only
    /// the longest 400 the facts list: song 24.04 s at clip 2.04 s is in the 401st.
    @Test func everyGapCountsNotOnlyTheListedOnes() async throws {
        let scratch = Scratch()
        let hop = 480
        let gaps = (0..<401).map { cycle in (cycle * 6 + 2) * hop..<(cycle * 6 + 6) * hop }
        let measured = try await Self.measure(Self.samples(frames: 30 * 48_000, gaps: gaps), scratch)
        let project = try MusicMomentProject.make(seconds: 7)
        var times: [(track: Double, clip: Double)] = [(24.04, 2.04)]
        for hopIndex in 2_380..<2_420 {
            for within in [0.0, 0.0049, 0.009_99] { times.append((Double(hopIndex) * 0.01 + within, 2.04)) }
        }
        times += [(25, 2), (26.5, 4)]
        let tally = try Self.certify(times, measured, project: project)
        #expect(tally.exact >= 4 && tally.there >= 4, "\(tally)")
        let review = MusicMomentRequest(trackSeconds: 24.04, clipSeconds: 2.04, rules: Self.rules)
        #expect(MusicPlacer.place(review, track: measured.track, facts: measured.facts, project: project, clipId: MusicMomentProject.clip).quality == .failed)
    }

    /// Kept facts with a list cut short, or kept as music-facts-3 kept them (the longest 400 silences and no silent
    /// frames), are measured again: a placement never works from a partial list.
    @Test func keptFactsWithACutListAreMeasuredAgain() async throws {
        let scratch = Scratch()
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": scratch.url.path], home: scratch.url)
        var asset = MusicAsset(file: "\(MusicMomentProject.id)/music-gaps.wav", sha256: String(repeating: "0", count: 64), durationSeconds: 30)
        let file = MusicRenderInput.url(for: asset, dataRoot: locations.root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let gaps = (0..<401).map { cycle in (cycle * 6 + 2) * 480..<(cycle * 6 + 6) * 480 }
        try WAVFile.write(Self.samples(frames: 30 * 48_000, gaps: gaps), to: file, channels: 1, encoding: .pcm16)
        asset.sha256 = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        let measured = try await MusicFactsReader.facts(for: asset, in: locations)
        #expect(measured.silences.count == 400)
        #expect(measured.silentFrames.runs.filter { $0.lowerBound > 0 && $0.upperBound < measured.silentFrames.count }.count == 401)
        let kept = MusicFactsStore.url(for: asset, in: locations)
        var cut = measured
        cut.silences.removeLast()
        try cut.json().write(to: kept)
        #expect(MusicFactsStore.kept(for: asset, in: locations) == nil)
        #expect(try await MusicFactsReader.facts(for: asset, in: locations) == measured)
        var old = try #require(JSONSerialization.jsonObject(with: measured.json()) as? [String: Any])
        old.removeValue(forKey: "silentFrames")
        try JSONSerialization.data(withJSONObject: old).write(to: kept)
        #expect(MusicFactsStore.kept(for: asset, in: locations) == nil)
        #expect(try await MusicFactsReader.facts(for: asset, in: locations) == measured)
        #expect(MusicFactsStore.kept(for: asset, in: locations) == measured)
    }

    /// The review's rounding case: a gap over [2, 4) s, and song and clip time 1.999999 s, which rounds to frame
    /// 96 000, the gap's first zero. Times either side of both edges, raw and rounded.
    @Test func theRoundedFrameIsCheckedAsWellAsTheTime() async throws {
        let scratch = Scratch()
        let measured = try await Self.measure(Self.samples(frames: 8 * 48_000, gaps: [96_000..<192_000]), scratch)
        let project = try MusicMomentProject.make(seconds: 7)
        let points = [1.97, 1.98, 1.989, 1.99, 1.995, 1.999, 1.999999, 2.0, 3.99, 3.999999, 4.0, 4.000001, 4.005, 4.01, 4.0105, 4.02, 4.5]
        let times = points.map { point in (track: point, clip: point < 2 ? point : point - 0.75) }
        let tally = try Self.certify(times, measured, project: project)
        #expect(tally.exact >= 2 && tally.there >= 2, "\(tally)")
        let review = MusicMomentRequest(trackSeconds: 1.999999, clipSeconds: 1.999999, rules: Self.rules)
        #expect(MusicPlacer.place(review, track: measured.track, facts: measured.facts, project: project, clipId: MusicMomentProject.clip).quality == .failed)
    }

    /// Gaps that start and end inside a 10 ms frame: the facts know sound to the frame, so a certified moment may sit in
    /// the silent part of a frame that also sounds, but sound always plays within that frame. Every gap here fills at
    /// least one whole frame (two frames long or more); a shorter one may fill none and is not measured.
    @Test func gapsInsideAFrameAreKnownToTheFrame() async throws {
        let scratch = Scratch()
        let frames = 12 * 48_000
        let gaps = [0..<7_123, 60_250..<75_811, 130_007..<131_700, 200_100..<201_300, 250_333..<251_293, 571_111..<frames]
        let measured = try await Self.measure(Self.samples(frames: frames, gaps: gaps), scratch)
        let project = try MusicMomentProject.make(seconds: 7)
        let low = max(0, (measured.facts.audibleStartSeconds ?? 0) - 0.04), high = (measured.facts.audibleEndSeconds ?? 12) + 0.04 - 7
        var times: [(track: Double, clip: Double)] = []
        let edges = gaps.flatMap { [$0.lowerBound, $0.upperBound] }.filter { $0 > 0 && $0 < frames }
        for edge in edges {
            for distance in [-1_441, -961, -720, -481, -480, -479, -240, -1, 0, 1, 239, 479, 480, 481, 720, 960, 1_441] {
                for shift in [0.0, -0.4] {
                    let point = (Double(edge + distance) + shift) / Self.rate
                    let offset = min(max(point - 3, low), high)
                    let target = point - offset
                    if target >= 0, target < 7 { times.append((point, target)) }
                }
            }
        }
        let tally = try Self.certify(times, measured, project: project, withinAFrame: true)
        #expect(tally.exact >= 20 && tally.there >= 20, "\(tally)")
    }
}
