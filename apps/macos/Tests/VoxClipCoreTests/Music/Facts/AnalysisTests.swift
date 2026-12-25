import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite("Stage A: features")
struct FeatureTests {
    @Test func hopIsTenMillisecondsRoundedHalfUp() {
        #expect(MusicFeatures.hop(rate: 48_000) == 480)
        #expect(MusicFeatures.hop(rate: 44_100) == 441)
        #expect(MusicFeatures.hop(rate: 22_050) == 221)
    }

    @Test func chunkSizesDoNotChangeTheFeatures() throws {
        let track = SyntheticTracks.click(bpm: 120, seconds: 6)
        let samples = track.allSamples()
        var whole = try MusicFeatureAccumulator(sampleRate: 48_000, channels: 2)
        try whole.append(samples)
        var pieces = try MusicFeatureAccumulator(sampleRate: 48_000, channels: 2)
        var start = 0, size = 1
        while start < samples.count {
            let end = min(samples.count, start + 2 * size)
            try pieces.append(Array(samples[start..<end]))
            start = end; size = size * 3 % 4_093 + 7
        }
        #expect(whole.finish() == pieces.finish())
    }

    /// B2: 10 s of ordinary stereo with the last 10 ms at 1e20 used to become an infinite lane and trap in the text.
    @Test func hugeOrBrokenSamplesMakeTheFileUnreadable() throws {
        let track = SyntheticTracks.click(bpm: 120, seconds: 10)
        var samples = track.allSamples()
        for index in (samples.count - 960)..<samples.count { samples[index] = 1e20 }
        var accumulator = try MusicFeatureAccumulator(sampleRate: 48_000, channels: 2)
        #expect(throws: MusicFactsError.unreadable("a sample is beyond +24 dBFS")) { try accumulator.append(samples) }
        #expect(accumulator.framesRead == 0, "a refused buffer leaves the accumulator as it was")
        for bad in [Float.nan, .infinity, 16] {
            var other = try MusicFeatureAccumulator(sampleRate: 48_000, channels: 1)
            #expect(throws: MusicFactsError.self) { try other.append([0.1, bad, 0.1]) }
        }
        var edge = try MusicFeatureAccumulator(sampleRate: 48_000, channels: 1)
        try edge.append([15.8, -15.8])
        var odd = try MusicFeatureAccumulator(sampleRate: 48_000, channels: 2)
        #expect(throws: MusicFactsError.self) { try odd.append([0.1, 0.1, 0.1]) }
    }

    @Test func lanesFromOutsideAreChecked() throws {
        let good = try runs([(1, 1e-4, [Float](repeating: 1e-5, count: 6))])
        #expect(good.frameCount == 100)
        func make(_ whole: [Float], bands: [[Float]]? = nil, rate: Double = 48_000, hop: Int = 480, frames: Int? = nil) throws -> MusicFeatures {
            try MusicFeatures(validating: rate, hopFrames: hop, sampleFrames: frames ?? whole.count * hop, whole: whole,
                              bands: bands ?? Array(repeating: whole, count: 6), peak: 0.1)
        }
        #expect(throws: MusicFactsError.self) { try make([1e-4], bands: []) }
        #expect(throws: MusicFactsError.self) { try make([1e-4, 1e-4], bands: Array(repeating: [1e-4], count: 6)) }
        #expect(throws: MusicFactsError.self) { try make([1e-4], hop: 0) }
        #expect(throws: MusicFactsError.self) { try make([1e-4], rate: -48_000) }
        #expect(throws: MusicFactsError.self) { try make([.infinity]) }
        #expect(throws: MusicFactsError.self) { try make([-1]) }
        #expect(throws: MusicFactsError.self) { try make([1e-4], frames: 2_000) }
        #expect(throws: MusicFactsError.self) { try MusicFactsAnalyzer.analyze(good, sha256: "not a digest") }
    }

    @Test func rejectsFormatsItCannotMeasure() {
        #expect(throws: MusicFactsError.self) { try MusicFeatureAccumulator(sampleRate: 4_000, channels: 2) }
        #expect(throws: MusicFactsError.self) { try MusicFeatureAccumulator(sampleRate: 48_000, channels: 0) }
        #expect(throws: MusicFactsError.self) { try MusicFeatureAccumulator(sampleRate: .nan, channels: 2) }
    }

    @Test func thirtyMinutesKeepOnlyTheFeaturesAndNoMore() throws {
        // 8 kHz mono keeps this fast in a debug build; the decoder always feeds 48 kHz (the bench times that case).
        let track = SyntheticTracks.click(bpm: 120, seconds: ProjectMusic.maximumDuration, rate: 8_000, channels: 1)
        var accumulator = try MusicFeatureAccumulator(sampleRate: 8_000, channels: 1, expectedSeconds: track.seconds)
        var start = 0
        while start < track.frameCount {
            try accumulator.append(track.render(from: start, count: 32_000))
            start += 32_000
        }
        #expect(throws: MusicFactsError.self) { try accumulator.append([0]) }
        let features = accumulator.finish()
        #expect(features.frameCount == 180_000)
        #expect(features.bands.allSatisfy { $0.count == 180_000 })
        let facts = try MusicFactsAnalyzer.analyze(features, sha256: track.digest)
        #expect(abs((facts.beat.bpm ?? 0) - 120) <= 0.1)
        #expect(facts.summary.count <= MusicFactsMethod.summaryLimit)
        #expect(facts.levels.whole.count <= 72)
    }

    /// B1: a long quiet bed before the sound used to build the range 10001..<30 in first-loud detection and trap.
    @Test func longQuietIntroDoesNotTrap() throws {
        let quiet = level(-72), loud = level(-69)
        let features = try runs([(100, quiet.whole, quiet.bands), (3, loud.whole, loud.bands)])
        let facts = try MusicFactsAnalyzer.analyze(features, sha256: laneDigest)
        #expect(facts.audibleStartSeconds == 100)
        for moment in facts.moments { #expect(moment.seconds >= 100 - 0.01, "\(moment.kind) at \(moment.seconds) is inside the quiet bed") }
        #expect(facts.summary.count <= MusicFactsMethod.summaryLimit)
    }

    /// Review 3, finding 2: every silent 10 ms frame is kept, past the 400 runs the list holds, and the list is made from
    /// them; a frame in an unlisted gap is not heard; a list cut short or frames that do not fit the track mean "measure
    /// again".
    @Test func everySilentFrameIsKeptPastTheList() throws {
        let loud = level(-20), silent = level(-120)
        var parts: [(seconds: Double, whole: Float, bands: [Float])] = []
        for _ in 0..<450 { parts += [(0.02, loud.whole, loud.bands), (0.04, silent.whole, silent.bands)] }
        parts.append((3, loud.whole, loud.bands))
        let facts = try MusicFactsAnalyzer.analyze(try runs(parts), sha256: laneDigest)
        let inner = facts.silentFrames.runs.filter { $0.lowerBound > 0 && $0.upperBound < facts.silentFrames.count }
        #expect(inner.count == 450 && inner.allSatisfy { $0.count == 4 })
        #expect(facts.silences.count == MusicFactsMethod.maximumSilences)
        #expect(facts.silences.last == MusicSilence(startSeconds: 23.96, endSeconds: 24))
        #expect(facts.problem == nil)
        #expect(try JSONDecoder().decode(MusicFacts.self, from: facts.json()) == facts)
        let lastGap = (449 * 6 + 2) * 480
        #expect(!facts.sounds(atFrame: lastGap) && !facts.sounds(atFrame: lastGap + 4 * 480 - 1), "the last gap, which the list leaves out")
        #expect(facts.sounds(atFrame: lastGap - 1) && facts.sounds(atFrame: lastGap + 4 * 480), "the sound either side of it")
        #expect(facts.sounds(atFrame: 0) && facts.sounds(atFrame: facts.frames - 1))
        #expect(!facts.sounds(atFrame: -1) && !facts.sounds(atFrame: facts.frames), "outside the track")
        var cut = facts
        cut.silences.removeLast()
        #expect(cut.problem?.contains("cut short") == true)
        var short = facts
        short.silentFrames = MusicFrameBits(count: facts.silentFrames.count - 1) { facts.silentFrames[$0] }
        #expect(short.problem?.contains("silent frames do not fit") == true)
    }
}

@Suite("Tempo, beats and bars")
struct BeatTests {
    @Test(arguments: [(87.0, 0), (120.0, 1), (174.0, 2)])
    func clickTracks(bpm: Double, index: Int) {
        let facts = [MeasuredTracks.click87, MeasuredTracks.click120, MeasuredTracks.click174][index]
        let track = SyntheticTracks.click(bpm: bpm)
        #expect(facts.beat.state == .clear)
        #expect(abs((facts.beat.bpm ?? 0) - bpm) <= 0.2)
        #expect(facts.beat.steady == true)
        let beats = matched(track.known.beats, facts.beat.beats, tolerance: 0.02, inside: 1...28)
        #expect(beats.share == 1, "worst beat miss \(beats.worst)")
        #expect(facts.beat.beatsPerBar == 4)
        let bars = matched(track.known.downbeats, facts.beat.bars.map(\.startSeconds), tolerance: 0.02, inside: 0...28)
        #expect(bars.share == 1, "worst bar miss \(bars.worst)")
        #expect(abs((facts.beat.bars.first?.startSeconds ?? -1) - 0.25) <= 0.02)
        #expect(facts.beat.sections.first?.barSource == .accents)
    }

    /// The faster pulse was chosen over 87: the text says the other reading.
    @Test func theOtherTempoIsNamed() {
        #expect(MeasuredTracks.click174.beat.alternativeBPM.map { abs($0 - 87) <= 0.2 } == true)
        #expect(MeasuredTracks.click174.summary.contains("87.0 BPM also fits"))
    }

    @Test func threeFourTime() {
        let facts = MeasuredTracks.threeFour
        #expect(abs((facts.beat.bpm ?? 0) - 120) <= 0.2)
        #expect(facts.beat.beatsPerBar == 3)
        #expect(abs((facts.beat.sections.first?.barSeconds ?? 0) - 1.5) <= 0.01)
        let known = SyntheticTracks.click(bpm: 120, beatsPerBar: 3).known.downbeats
        #expect(matched(known, facts.beat.bars.map(\.startSeconds), tolerance: 0.02, inside: 0...28).share == 1)
    }

    @Test func tempoChange() {
        let facts = MeasuredTracks.tempoChange
        #expect(facts.beat.sections.count == 2)
        #expect(facts.beat.steady == false)
        guard facts.beat.sections.count == 2 else { return }
        #expect(abs(facts.beat.sections[0].bpm - 100) <= 0.5)
        #expect(abs(facts.beat.sections[1].bpm - 130) <= 0.5)
        #expect(abs(facts.beat.sections[1].startSeconds - 24.25) <= 60.0 / 130 + 0.02)
        let track = SyntheticTracks.tempoChange()
        #expect(matched(track.known.beats, facts.beat.beats, tolerance: 0.02, inside: 1...22).share == 1)
        #expect(matched(track.known.beats, facts.beat.beats, tolerance: 0.02, inside: 27...46).share == 1)
        #expect(facts.summary.contains("2 tempo sections"))
        #expect(facts.beat.sections.allSatisfy { $0.endSeconds <= facts.durationSeconds })
    }

    /// M12: a section without accents of its own gets no bars, even when the other section's are clear.
    @Test func eachSectionEarnsItsOwnBars() throws {
        let facts = try SyntheticTracks.tempoChange(accentsAfterChange: false).facts()
        #expect(facts.beat.sections.count == 2)
        guard facts.beat.sections.count == 2 else { return }
        #expect(facts.beat.sections[0].barSource == .accents)
        #expect(facts.beat.sections[1].barSource == nil)
        #expect(!facts.beat.bars.contains { $0.section == 1 })
        #expect(facts.summary.contains("bars in 1 of 2 sections"))
    }

    /// M12: a bar the file ends inside is marked and ends with the file.
    @Test func aLastBarThatIsNotWholeIsMarked() throws {
        let facts = try SyntheticTracks.click(bpm: 120, seconds: 29).facts()
        let last = try #require(facts.beat.bars.last)
        #expect(!last.whole)
        #expect(last.startSeconds + last.seconds <= facts.durationSeconds + 0.001)
        #expect(facts.beat.bars.dropLast().allSatisfy { $0.whole })
        #expect(facts.beat.sections.allSatisfy { $0.endSeconds <= facts.durationSeconds })
    }

    @Test func noBeatGivesNone() {
        let facts = MeasuredTracks.noBeat
        #expect(facts.beat.state == .none)
        #expect(facts.beat.beats.isEmpty)
        #expect(facts.beat.bars.isEmpty)
        #expect(facts.beat.bpm == nil)
        #expect(facts.summary.contains("No beat"))
        #expect(!facts.moments.contains { $0.kind == .drop })
    }

    @Test func dropTrackBarsLineUp() {
        let facts = MeasuredTracks.drop
        #expect(abs((facts.beat.bpm ?? 0) - 120) <= 0.2)
        #expect(facts.beat.beatsPerBar == 4)
        let known = SyntheticTracks.drop().known.downbeats
        #expect(matched(known, facts.beat.bars.map(\.startSeconds), tolerance: 0.02, inside: 0...27).share == 1)
    }

    @Test func silenceAndOneSecond() throws {
        let silent = MeasuredTracks.facts(SyntheticTracks.silence())
        #expect(silent.silent)
        #expect(silent.beat.state == .none)
        #expect(silent.moments.isEmpty)
        #expect(silent.levels.whole.allSatisfy { $0 == -90 })
        #expect(silent.summary.contains("nothing above the sound gate of -70.0 dBFS"))
        let short = MeasuredTracks.facts(SyntheticTracks.click(bpm: 120, seconds: 1))
        #expect(!short.silent)
        #expect(short.durationSeconds == 1)
        #expect(short.beat.state == .none)
        #expect(short.beat.noBeat == .tooShort)
    }
}

@Suite("Moments and summary")
struct MomentTests {
    func moments(_ facts: MusicFacts, _ kind: MusicMoment.Kind) -> [MusicMoment] { facts.moments.filter { $0.kind == kind } }

    @Test func dropsBreakFirstLoudAndEnding() {
        let facts = MeasuredTracks.drop
        let drops = moments(facts, .drop).map(\.seconds)
        #expect(drops.count == 2)
        #expect(abs((nearest(10, in: drops) ?? 0) - 10) <= 0.02)
        #expect(abs((nearest(24, in: drops) ?? 0) - 24) <= 0.02)
        #expect(moments(facts, .drop).allSatisfy { $0.sharp && $0.parts.contains(.low) })
        let breaks = moments(facts, .breakdown)
        #expect(breaks.count == 1)
        #expect(abs((breaks.first?.seconds ?? 0) - 20) <= 0.02)
        #expect(abs((moments(facts, .firstLoud).first?.seconds ?? 0) - 10) <= 0.02)
        let ending = moments(facts, .ending).first
        #expect(abs((ending?.endSeconds ?? 0) - 32) <= 0.05)
        #expect(abs((ending?.seconds ?? 0) - 28) <= 0.3, "a linear fade's start is gradual")
        #expect(ending?.ending == .fadesOut && ending?.sharp == false)
        let build = moments(facts, .buildUp).first
        #expect(build != nil && build?.sharp == false)
        #expect((6.0...8.0).contains(build?.seconds ?? 0))
        #expect(abs((build?.endSeconds ?? 0) - 10) <= 0.02)
        #expect(moments(facts, .hardStop).isEmpty)
    }

    @Test func hardStopBeforeTheDrop() {
        let facts = MeasuredTracks.dropWithStop
        let stop = moments(facts, .hardStop).first
        #expect(abs((stop?.seconds ?? 0) - 9.6) <= 0.02)
        #expect(abs((stop?.endSeconds ?? 0) - 10) <= 0.02)
        let drop = moments(facts, .drop).first { abs($0.seconds - 10) <= 0.02 }
        #expect(abs((drop?.afterStopSeconds ?? 0) - 0.4) <= 0.02)
        #expect(facts.summary.contains("after a 0.4"))
    }

    @Test func clickTracksHaveNoFalseChanges() {
        for facts in [MeasuredTracks.click87, MeasuredTracks.click120, MeasuredTracks.click174, MeasuredTracks.threeFour] {
            #expect(!facts.moments.contains { [.drop, .breakdown, .hardStop, .buildUp].contains($0.kind) })
        }
    }

    /// M11 and M9: only what was measured, sharp times to the millisecond, the stored numbers in the text.
    @Test func summaryIsShortAndMeasured() throws {
        for facts in [MeasuredTracks.drop, MeasuredTracks.dropWithStop, MeasuredTracks.tempoChange, MeasuredTracks.noBeat, MeasuredTracks.click174] {
            #expect(facts.summary.count <= MusicFactsMethod.summaryLimit)
            #expect(facts.summary.hasPrefix("Track "))
            for word in ["bass", "drum", "kick", "snare", "highs", "everything", "instrument"] {
                #expect(!facts.summary.lowercased().contains(word), "\(word) in: \(facts.summary)")
            }
        }
        let facts = MeasuredTracks.drop
        let summary = facts.summary
        #expect(summary.contains("Tempo 120.0 BPM"))
        let drop = try #require(moments(facts, .drop).max { $0.strengthDb < $1.strengthDb })
        #expect(summary.contains("\(String(format: "%.3f", drop.seconds)) s: drop, \(String(format: "%.1f", drop.strengthDb)) dB louder"))
        #expect(summary.contains("low sounds"))
        #expect(summary.contains("4 beats, 2.000 s each"))
        #expect(summary.contains("about "), "gradual changes are approximate")
        #expect(summary.contains("Level every 0.5 s"))
    }

    /// M10: 90 tempo sections stay inside the limit, with the main tempo, the bars and the main moment first.
    @Test func ninetySectionsStayInsideTheLimit() {
        var facts = MeasuredTracks.tempoChange
        let pattern = facts.beat.sections
        facts.beat.sections = (0..<90).map { index in
            var section = pattern[index % 2]
            section.startSeconds = Double(index) * 20 + 0.25
            section.endSeconds = section.startSeconds + 19.9
            return section
        }
        facts.durationSeconds = 1_800
        let summary = facts.summary
        print("90 tempo sections: \(summary.count) characters")
        #expect(summary.count < 1_500, "\(summary.count) characters")
        #expect(summary.contains("90 tempo sections"))
        let lines = summary.split(separator: "\n")
        #expect(lines.count >= 3 && lines[1].hasPrefix("Tempo ") && lines[2].hasPrefix("Bars"))
        #expect(summary.contains("Moments:"))
    }

    @Test func sameFeaturesSameBytesAndAVersion() throws {
        let track = SyntheticTracks.drop()
        let features = try track.features()
        let first = try MusicFactsAnalyzer.analyze(features, sha256: track.digest).json()
        let second = try MusicFactsAnalyzer.analyze(features, sha256: track.digest).json()
        #expect(first == second)
        #expect(!String(decoding: first, as: UTF8.self).contains("summary"), "no prose is stored")
        let facts = try JSONDecoder().decode(MusicFacts.self, from: first)
        #expect(facts.method == "music-facts-4")
        #expect(facts.isCurrent(for: track.digest))
        #expect(!facts.isCurrent(for: laneDigest))
        var stale = facts
        stale.method = "music-facts-1"
        #expect(!stale.isCurrent(for: track.digest))
    }

    @Test func stopComesOutAsCancellation() async throws {
        let features = try SyntheticTracks.drop().features()
        let task = Task { try MusicFactsAnalyzer.analyze(features, sha256: laneDigest) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// A cached result someone edited: the text never traps, and the placer refuses numbers that do not fit the track.
    @Test func wildNumbersFromACacheDoNotTrap() throws {
        var facts = MeasuredTracks.drop
        let huge = 1e300
        facts.levels.whole = [huge, -huge]; facts.levels.stepSeconds = huge
        facts.beat.coverage = huge; facts.beat.confidence = huge; facts.beat.bpm = huge; facts.beat.alternativeBPM = -huge
        facts.beat.sections[0].bpm = huge; facts.beat.sections[0].barSeconds = huge; facts.beat.sections[0].barConfidence = huge
        facts.beat.bars[0].seconds = huge
        facts.moments[0].strengthDb = huge; facts.moments[0].endSeconds = -huge
        facts.averageDb = huge; facts.peakDbfs = -huge
        #expect(facts.summary.count <= MusicFactsMethod.summaryLimit)
        var none = facts
        none.beat.state = .none; none.beat.noBeat = .lowCoverage
        #expect(none.summary.count <= MusicFactsMethod.summaryLimit)
        #expect(facts.problem != nil)
        facts.durationSeconds = huge
        #expect(facts.summary.count <= MusicFactsMethod.summaryLimit)
    }
}
