import AVFoundation
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia

/// The strongest check of music placement (doc/spec/music.md §9.5): 200 seeded random clips (parts in any order, cut
/// words, clip speeds, timed speeds, present beds with segments and gains) and a random moment for each. Every answer that
/// says the moment plays is rendered by the app's own bed renderer on a track whose every sample tells its own position,
/// and the moment must be found at the frame asked, within one frame, at the gain claimed and never under the floor.
/// Every tenth goes through `MusicBedRenderer.stage` from a file; the rest through the plan and mix it writes. No rule of
/// the mix is copied here: what plays is read from the rendered samples.
@Suite(.serialized, .offlineFixtures) struct MusicMomentRandomTests {
    struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
        mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func range(_ low: Double, _ high: Double) -> Double { low + (high - low) * unit() }
        mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
        mutating func chance(_ share: Double) -> Bool { unit() < share }
        mutating func pick<T>(_ values: [T]) -> T { values[int(0...(values.count - 1))] }
        /// Milliseconds, as a creator's numbers are.
        mutating func ms(_ low: Double, _ high: Double) -> Double { (range(low, high) * 1_000).rounded() / 1_000 }
    }

    struct Case {
        let project: Project
        let facts: MusicFacts
        let request: MusicMomentRequest
        let current: ProjectMusic?
    }

    static let tracks = [MeasuredTracks.drop, MeasuredTracks.click120, MeasuredTracks.tempoChange, MeasuredTracks.noBeat]

    static func makeCase(_ seed: UInt64) throws -> Case {
        var random = Generator(state: seed)
        let facts = random.pick(tracks)
        let seconds = Double(random.int(16...48)) / 2
        let words = Int(seconds / 0.5)
        var parts: [ClosedRange<Int>]?
        if random.chance(0.6) {
            var ranges: [ClosedRange<Int>] = []
            var start = random.int(0...3)
            for _ in 0..<random.int(1...3) where start < words - 2 {
                let end = min(words - 1, start + random.int(3...12))
                ranges.append(start...end)
                start = end + 1 + random.int(0...3)
            }
            if ranges.count > 1, random.chance(0.6) { ranges.shuffle(using: &random) }
            parts = ranges.isEmpty ? nil : ranges
        }
        let playing = (parts ?? [0...(words - 1)]).flatMap { Array($0) }
        let cut = playing.dropFirst().dropLast().filter { _ in random.chance(0.12) }
        let speed = random.chance(0.5) ? 1 : random.pick([0.5, 0.75, 0.9, 1.1, 1.25, 1.5, 2])
        var timed: [(start: Double, end: Double, rate: Double)] = []
        for _ in 0..<random.int(0...2) {
            let word = random.pick(playing)
            let start = Double(word) * 0.5, end = start + Double(random.int(1...4)) * 0.5
            timed.append((start, end, random.pick([0.5, 0.7, 1.3, 1.6, 2, 3])))
        }
        let rate = random.chance(0.25) ? 44_100 : 48_000
        let project = try MusicMomentProject.make(seconds: seconds, rate: rate, parts: parts, cut: cut, speed: speed, timedSpeeds: timed)
        let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
        let trackSeconds = Double(facts.frames) / 48_000
        var current: ProjectMusic?
        if random.chance(0.6) {
            var entry = MusicMomentProject.track(facts)
            entry.gainDb = random.pick([-20, -14, -26])
            entry.fadeInSeconds = random.pick([0, 0.5, 1])
            entry.fadeOutSeconds = random.pick([0, 1.5])
            entry.startOffsetSeconds = random.ms(0, trackSeconds / 2)
            if random.chance(0.6) {
                let source = playing.map { Double($0) * 0.5 }
                entry.segments = (0..<random.int(1...4)).map { index in
                    let from = random.ms(0, trackSeconds - 2)
                    let loop = random.chance(0.15)
                    let length = loop ? random.ms(1, 12) : random.ms(0.5, min(12, trackSeconds - from) - 0.001)
                    var points: [GainPoint]?
                    if random.chance(0.4) { points = [GainPoint(t: 0, db: random.ms(-20, 6)), GainPoint(t: length / 2, db: random.ms(-20, 6))] }
                    return MusicSegment(id: "seg-\(index)", anchorSeconds: random.pick(source) + random.ms(0, 0.4), lengthSeconds: length,
                                        songFromSeconds: from, loop: loop, gainDb: random.pick([0, 0, -3, -12, -40, 6]),
                                        fadeInSeconds: random.pick([0, 0.2, 1]), fadeOutSeconds: random.pick([0, 0.3]), gainPoints: points)
                }
            }
            current = entry
        }
        let drops = facts.moments.filter { $0.kind == .drop }.map(\.seconds)
        var point = !drops.isEmpty && random.chance(0.5) ? random.pick(drops) : random.ms(1, trackSeconds - 1)
        var clip = random.chance(0.1) ? Double(clock.outputFrames - 1) / 48_000 : random.ms(0, clock.seconds)
        // Some clips ask for what a present whole bed already plays (its offset plus the clip time, before it loops); the
        // renderer still decides whether it does.
        if let current, current.segments == nil, random.chance(0.35) {
            clip = random.ms(0, min(clock.seconds, trackSeconds - current.startOffsetSeconds - 0.5))
            point = current.startOffsetSeconds + clip
        }
        var rules = MusicPlacementRules()
        rules.cuts = random.chance(0.3) ? .quietSpots : .bars
        rules.noSilence = random.chance(0.7)
        if random.chance(0.3) { rules.dipDb = nil }
        if random.chance(0.3) { rules.liftDb = random.pick([nil, -4, 6]) }
        if random.chance(0.3) { rules.fadeInSeconds = random.pick([0, 2]); rules.fadeOutSeconds = random.pick([0, 3]) }
        if random.chance(0.2) { rules.quietCrossfadeSeconds = 1 }
        return Case(project: project, facts: facts, request: MusicMomentRequest(trackSeconds: point, clipSeconds: clip, rules: rules),
                    current: current)
    }

    @Test(.timeLimit(.minutes(10))) func everyMomentCalledExactIsHeardThere() async throws {
        let positions = Dictionary(uniqueKeysWithValues: Self.tracks.map { ($0.sha256 + "\($0.frames)", MusicMomentRender.positionTrack(frames: $0.frames)) })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-music-moment-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var counts: [MusicPlacement.Quality: Int] = [:], staged = 0, clocks = 0
        var reasons: [String: Int] = [:]
        for seed in 0..<200 {
            let item = try Self.makeCase(UInt64(seed) &* 7_919 &+ 11)
            let project = try MusicMomentProject.with(item.current, in: item.project)
            let placement = MusicPlacer.place(item.request, track: MusicMomentProject.track(item.facts), facts: item.facts, project: project,
                                              clipId: MusicMomentProject.clip)
            counts[placement.quality, default: 0] += 1
            if placement.quality == .failed {
                let reason = String((placement.reasons.last ?? "").filter { !$0.isNumber && $0 != "." }.prefix(48))
                reasons[reason, default: 0] += 1
                continue
            }
            let entry = try #require(placement.entry), landing = try #require(placement.landing)
            let clock = try MusicBedClock.of(project: project, clipId: MusicMomentProject.clip)
            // The clock the export path prepares is this clock.
            // Applied, the export path prepares this clock and the music the renderer gets.
            let applied = try MusicProject.setting(entry, clipId: MusicMomentProject.clip, in: project)
            let plan = try RenderCallerInputs.editPlan(project: applied, clipID: MusicMomentProject.clip)
            let prepared = try RenderCallerInputs.prepare(RenderRequest(sourceURL: URL(fileURLWithPath: applied.media.source.absolutePath), plan: plan,
                output: OutputSpec(size: PixelSize(width: 320, height: 180), fps: 30, videoBitrate: 1_000_000)),
                project: applied, clipID: MusicMomentProject.clip, dataRoot: scratch)
            #expect(prepared.musicBedClock == clock, "seed \(seed)")
            clocks += 1
            let rendered = try #require(prepared.music?.entry)
            let trackFrame = Int((item.request.trackSeconds * 48_000).rounded()), outputFrame = Int((item.request.clipSeconds * 48_000).rounded())
            let track = try #require(positions[item.facts.sha256 + "\(item.facts.frames)"])
            let heard: [MusicMomentRender.Heard]
            if seed % 10 == 0 {
                heard = try await Self.stagedHeard(rendered, clock: clock, track: track, trackFrame: trackFrame, near: outputFrame, in: scratch)
                staged += 1
            } else {
                heard = try MusicMomentRender.heard(rendered, clock: clock, track: track, trackFrame: trackFrame, near: outputFrame)
            }
            let match = heard.first { $0.frame == landing.outputFrame }
            #expect(match != nil && abs(landing.outputFrame - outputFrame) <= 1, "seed \(seed): claimed \(landing), heard \(heard)")
            if let match {
                #expect(abs(match.gainDb - landing.gainDb) < 0.01 && match.gainDb >= MusicPlacer.audibleFloorDb - 0.01,
                        "seed \(seed): rendered \(match.gainDb) dB, claimed \(landing.gainDb) dB")
            }
        }
        print("music-moment-random exact \(counts[.exact] ?? 0) alreadyThere \(counts[.alreadyThere] ?? 0) failed \(counts[.failed] ?? 0) staged \(staged) clocks \(clocks)")
        print("music-moment-random refusals \(reasons.sorted { $0.value > $1.value }.prefix(8).map { "\($0.value)× \($0.key)" })")
        #expect((counts[.exact] ?? 0) >= 80 && (counts[.alreadyThere] ?? 0) >= 10, "most random moments can be placed")
    }

    /// The same as `MusicMomentRender.heard`, through `MusicBedRenderer.stage` from float CAF files.
    static func stagedHeard(_ entry: ProjectMusic, clock: MusicBedClock, track: [Float], trackFrame: Int, near outputFrame: Int,
                            in scratch: URL) async throws -> [MusicMomentRender.Heard] {
        var swapped = track
        swapped.swapAt(2 * trackFrame, 2 * trackFrame + 1)
        var beds: [[Float]] = []
        for (name, samples) in [("plain", track), ("swapped", swapped)] {
            let url = scratch.appendingPathComponent("\(name).caf")
            try? FileManager.default.removeItem(at: url)
            try MusicBedTests.caf(samples, channels: 2, to: url)
            let lease = try await MusicBedRenderer.stage(MusicRenderInput(entry: entry, assetURL: url), composition: AVMutableComposition(),
                                                         voiceTrack: nil, durationSeconds: clock.seconds, scratchRoot: scratch, mapTime: clock.time)
            beds.append(try MusicBedTests.readBed(lease.url))
            try? FileManager.default.removeItem(at: lease.url.deletingLastPathComponent())
        }
        let speech = Array(repeating: MusicMix.silenceFloorDb, count: Int((clock.seconds / MusicMix.frameSeconds).rounded(.up)))
        let decoded = Array(track.prefix(2 * min(track.count / 2, Int(((MusicBedLayout.decodeSeconds(entry, durationSeconds: clock.seconds) + 0.05) * 48_000).rounded()))))
        let plan = try #require(MusicBedPlan(track: decoded, speech: speech, entry: entry, outputFrames: clock.outputFrames, rate: 48_000, mapTime: clock.time))
        let bed = pow(10, plan.bedGainDb / 20), lift = 1 - Double(track[2 * trackFrame])
        let from = max(0, outputFrame - 1), to = min(clock.outputFrames, outputFrame + 2)
        return (from..<to).compactMap { frame in
            let difference = Double(beds[0][2 * frame + 1]) - Double(beds[1][2 * frame + 1])
            return difference == 0 ? nil : MusicMomentRender.Heard(frame: frame, gainDb: 20 * log10(abs(difference) / lift / bed))
        }
    }
}

extension MusicMomentRandomTests.Generator: RandomNumberGenerator {}
