import CryptoKit
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

@Suite("Built-in sounds")
struct SoundTests {
    @Test(arguments: BuiltInSound.allCases)
    func eachSoundHasCleanEdgesAndAKnownLevel(kind: BuiltInSound) throws {
        let sound = BuiltInSounds.make(SoundSettings(kind))
        #expect(sound.frames == Int((kind.defaultSeconds * 48_000).rounded()))
        #expect(sound.samples.allSatisfy { $0.isFinite })
        // No click at the edges: the first and last frames are exactly 0 and the first steps are tiny.
        #expect(sound.samples[0] == 0 && sound.samples[1] == 0)
        #expect(sound.samples[sound.samples.count - 1] == 0 && sound.samples[sound.samples.count - 2] == 0)
        for channel in 0..<2 {
            #expect(abs(sound.samples[2 + channel] - sound.samples[channel]) < 0.005)
            let last = sound.samples.count - 2 + channel
            #expect(abs(sound.samples[last] - sound.samples[last - 2]) < 0.005)
        }
        // The peak it promises, and a loudness it reports.
        let levels = sound.levels
        #expect(abs((levels.truePeakDbtp ?? 0) - kind.defaultPeakDb) < 0.05)
        #expect((levels.samplePeakDbfs ?? 0) <= (levels.truePeakDbtp ?? 0) + 0.001)
        let loudness = try #require(levels.loudnessLufs)
        #expect(loudness < kind.defaultPeakDb && loudness > kind.defaultPeakDb - 40)
    }

    /// Minor 3: the mean of each channel, against the sound's peak, for the shortest, the loudest, hard-panned and long
    /// sounds. The 25 Hz high-pass comes before the edges, so the mean is small, not exactly 0.
    @Test func eachChannelHasNoDC() {
        let cases = [SoundSettings(.tick, lengthSeconds: 0.01), SoundSettings(.tick), SoundSettings(.hit, peakDb: -1),
                     SoundSettings(.pop, pan: -1), SoundSettings(.chime, pan: 1), SoundSettings(.riser, lengthSeconds: 30),
                     SoundSettings(.whoosh, lengthSeconds: 0.15, pan: 1)] + BuiltInSound.allCases.map { SoundSettings($0) }
        var worst = 0.0
        defer { print(String(format: "DC: the largest channel mean is %.4f %% of its sound's peak", 100 * worst)) }
        for settings in cases {
            let sound = BuiltInSounds.make(settings)
            let peak = Double(sound.samples.map { abs($0) }.max() ?? 0)
            for channel in 0..<2 {
                var sum = 0.0
                for frame in 0..<sound.frames { sum += Double(sound.samples[2 * frame + channel]) }
                let mean = sum / Double(sound.frames)
                worst = max(worst, abs(mean) / peak)
                #expect(abs(mean) <= 0.02 * peak, "\(settings.kind) \(settings.lengthSeconds) s pan \(settings.pan) channel \(channel): mean \(mean), peak \(peak)")
            }
        }
    }

    @Test func sameValuesSameBytesOtherValuesOtherSound() throws {
        for kind in BuiltInSound.allCases {
            let settings = SoundSettings(kind, brightness: 0.3, pitchSemitones: 2, pan: -0.4)
            let first = BuiltInSounds.make(settings), second = BuiltInSounds.make(settings)
            #expect(first.samples == second.samples)
            #expect(try WAVFile.data(interleaved: first.samples) == WAVFile.data(interleaved: second.samples))
            var other = settings
            other.brightness = 0.9
            #expect(BuiltInSounds.make(other).samples != first.samples)
            other = settings; other.pitchSemitones = -3
            #expect(BuiltInSounds.make(other).samples != first.samples)
        }
        var noisy = SoundSettings(.whoosh)
        let base = BuiltInSounds.make(noisy).samples
        noisy.variation = 1
        #expect(BuiltInSounds.make(noisy).samples != base)
    }

    @Test func panPlacesTheSound() {
        let left = BuiltInSounds.make(SoundSettings(.pop, pan: -1)).samples
        var leftEnergy = 0.0, rightEnergy = 0.0
        for index in stride(from: 0, to: left.count, by: 2) {
            leftEnergy += Double(left[index] * left[index]); rightEnergy += Double(left[index + 1] * left[index + 1])
        }
        #expect(rightEnergy < 1e-12 && leftEnergy > 0)
    }

    @Test func lengthsAreHonouredAndClamped() {
        let riser = BuiltInSounds.make(SoundSettings(.riser, lengthSeconds: 7.25))
        #expect(riser.frames == 348_000)
        let tooLong = BuiltInSounds.make(SoundSettings(.tick, lengthSeconds: 5))
        #expect(tooLong.settings.lengthSeconds == 0.15)
        let silly = BuiltInSounds.make(SoundSettings(.chime, brightness: .nan, pan: 9, peakDb: 3))
        #expect(silly.settings.brightness == 0.5 && silly.settings.pan == 1 && silly.settings.peakDb == -1)
    }

    @Test func riserEndsExactlyOnItsTimeAndPeaksLate() throws {
        let placement = try SoundPlacement.ending(SoundSettings(.riser, lengthSeconds: 1.55), at: 10.17)
        let end = Int((10.17 * 48_000).rounded())
        #expect(Int((placement.startSeconds * 48_000).rounded()) + Int((1.55 * 48_000).rounded()) == end)
        let bed = try SoundBed.render([placement], lengthSeconds: 12)
        var loudest = 0, peak: Float = 0
        for frame in 0..<bed.frames where abs(bed.samples[2 * frame]) > peak { peak = abs(bed.samples[2 * frame]); loudest = frame }
        #expect(loudest < end && loudest > end - Int(0.2 * 48_000))
        #expect(bed.samples[2 * (end - 1)] == 0 && bed.samples[2 * end] == 0)
    }

    @Test func bedLaysSoundsAndTrimsAtItsEdges() throws {
        let placements = [SoundPlacement(SoundSettings(.tick), at: 0.5), SoundPlacement(SoundSettings(.tick), at: 0.5, gainDb: -6),
                          SoundPlacement(SoundSettings(.chime), at: 2.9), SoundPlacement(SoundSettings(.whoosh), at: -0.1),
                          SoundPlacement(SoundSettings(.riser, lengthSeconds: 30), at: 500)]
        let bed = try SoundBed.render(placements, lengthSeconds: 3)
        #expect(bed.frames == 144_000)
        #expect(bed.trimmed == [2, 3])
        #expect(bed.skipped == [4])
        #expect(bed.overFullScaleDb == nil)
        // Two ticks on the same frame add: 1 + 10^(−6/20) times one tick.
        let tick = BuiltInSounds.make(SoundSettings(.tick))
        let at = 24_000 + 100
        #expect(abs(Double(bed.samples[2 * at]) - Double(tick.samples[200]) * (1 + pow(10, -6.0 / 20))) < 1e-6)
        #expect(bed.samples[bed.samples.count - 1] == 0)
        #expect(try SoundBed.render(placements, lengthSeconds: 3).samples == bed.samples)
    }

    /// Minor 3: a trim that keeps one frame drops the sound instead of leaving an unfaded sample.
    @Test func aOneFrameTrimIsSilent() throws {
        let bed = try SoundBed.render([SoundPlacement(SoundSettings(.hit), at: -10.0 / 48_000)], lengthSeconds: 1.0 / 48_000)
        #expect(bed.frames == 1)
        #expect(bed.samples == [0, 0])
        #expect(bed.trimmed == [0])
    }

    /// M19: five default hits together go over full scale: the answer says by how much, and nothing is clamped.
    @Test func clippingIsReportedNotHidden() throws {
        let hits = Array(repeating: SoundPlacement(SoundSettings(.hit), at: 0.1), count: 5)
        let bed = try SoundBed.render(hits, lengthSeconds: 2)
        let over = try #require(bed.overFullScaleDb)
        print(String(format: "five default hits on one frame: %.2f dB over full scale", over))
        #expect(abs(over - (-12 + 20 * log10(5))) < 0.1, "over by \(over) dB")
        #expect(bed.samples.contains { abs($0) > 1 })
        #expect(throws: WAVFile.Problem.self) { try WAVFile.data(interleaved: bed.samples) }
        #expect(try WAVFile.data(interleaved: bed.samples, encoding: .float32).count > 0)
    }

    /// B3 and M18: the timeline is bounded before any arithmetic.
    @Test func bedInputsAreChecked() {
        let tick = SoundSettings(.tick)
        #expect(throws: MusicFactsError.self) { try SoundBed.render([], lengthSeconds: 181) }
        #expect(throws: MusicFactsError.self) { try SoundBed.render([], lengthSeconds: 1e30) }
        #expect(throws: MusicFactsError.self) { try SoundBed.render([], lengthSeconds: .nan) }
        #expect(throws: MusicFactsError.self) { try SoundBed.render(Array(repeating: SoundPlacement(tick, at: 0), count: 101), lengthSeconds: 1) }
        #expect(throws: MusicFactsError.self) { try SoundBed.render([SoundPlacement(tick, at: 1e30)], lengthSeconds: 1) }
        #expect(throws: MusicFactsError.self) { try SoundBed.render([SoundPlacement(tick, at: .infinity)], lengthSeconds: 1) }
        #expect(throws: MusicFactsError.self) { try SoundBed.render([SoundPlacement(tick, at: 0, gainDb: 1e30)], lengthSeconds: 1) }
        #expect(throws: MusicFactsError.self) { try SoundBed.render([SoundPlacement(tick, at: 0)], lengthSeconds: 1, speechDb: 30) }
        #expect(throws: MusicFactsError.self) { try SoundPlacement.ending(SoundSettings(.riser), at: 1e30) }
    }

    @Test func soundsFollowTheVoiceLevel() throws {
        let placement = [SoundPlacement(SoundSettings(.pop), at: 0.1)]
        let reference = try SoundBed.render(placement, lengthSeconds: 0.5)
        let quieter = try SoundBed.render(placement, lengthSeconds: 0.5, speechDb: -26)
        #expect(abs((reference.levels.truePeakDbtp ?? 0) - (quieter.levels.truePeakDbtp ?? 0) - 6) < 0.05)
    }

    /// All six under a voice through the app's loudness step (−14 LUFS by one gain, true peak held at −1 dBTP): after
    /// the gain, the sounds must not push the true peak over −1 dBTP, or the test says by how much.
    @Test func allSixUnderAVoiceStayUnderTheCeiling() throws {
        let voice = SyntheticVoice(seconds: 12, speechDb: -20)
        let words = voice.wordStarts
        func word(near seconds: Double) -> Double { nearest(seconds, in: words) ?? seconds }
        let hitAt = word(near: 6)
        let placements: [SoundPlacement] = [
            SoundPlacement(SoundSettings(.tick), at: word(near: 1)), SoundPlacement(SoundSettings(.tick), at: word(near: 1.6)),
            SoundPlacement(SoundSettings(.whoosh), at: word(near: 3) - 0.2),
            try SoundPlacement.ending(SoundSettings(.riser, lengthSeconds: 1.55), at: hitAt),
            SoundPlacement(SoundSettings(.hit), at: hitAt),
            SoundPlacement(SoundSettings(.pop, pan: 0.3), at: word(near: 8)),
            SoundPlacement(SoundSettings(.chime), at: word(near: 10)),
        ]
        let bed = try SoundBed.render(placements, lengthSeconds: 12, speechDb: voice.speechDb)
        let alone = voice.stereo
        var mix = alone
        for index in mix.indices { mix[index] += bed.samples[index] }
        func measure(_ interleaved: [Float]) throws -> (integratedLufs: Double?, truePeakDbtp: Double?) {
            var meter = try SocialLoudnessMeter(sampleRate: 48_000, channels: 2)
            try meter.append(interleaved)
            let measured = meter.finish()
            return (measured.integratedLufs(), measured.truePeakDbtp)
        }
        let voiceOnly = try measure(alone), mixed = try measure(mix)
        let voiceGain = SocialLoudness.decide(measuredLufs: voiceOnly.integratedLufs, truePeakDbtp: voiceOnly.truePeakDbtp)
        let mixGain = SocialLoudness.decide(measuredLufs: mixed.integratedLufs, truePeakDbtp: mixed.truePeakDbtp)
        let voicePeak = (voiceOnly.truePeakDbtp ?? -99) + voiceGain.gainDb
        let mixPeak = (mixed.truePeakDbtp ?? -99) + mixGain.gainDb
        let over = mixPeak - SocialLoudness.ceilingDbtp
        print(String(format: "voice alone: %.2f LUFS, true peak %.2f dBTP, after the gain %.2f dBTP", voiceOnly.integratedLufs ?? 0,
                     voiceOnly.truePeakDbtp ?? 0, voicePeak))
        print(String(format: "voice + six sounds: %.2f LUFS, true peak %.2f dBTP, gain %.2f dB, after the gain %.2f dBTP (%@ the ceiling by %.2f dB)",
                     mixed.integratedLufs ?? 0, mixed.truePeakDbtp ?? 0, mixGain.gainDb, mixPeak, over > 0 ? "over" : "under", abs(over)))
        #expect(voicePeak <= SocialLoudness.ceilingDbtp, "the synthetic voice itself is under the ceiling")
        #expect(over <= 0, "the bed pushes the peak \(String(format: "%.2f", over)) dB over −1 dBTP after the loudness step")
        // Sounds in the voice's pauses add quieter blocks to the gated loudness, so the export lifts the whole clip a
        // little; reported, and held under 3 LU.
        let shift = (voiceOnly.integratedLufs ?? 0) - (mixed.integratedLufs ?? 0)
        print(String(format: "the bed lowers the gated loudness by %.2f LU, so the export gains the clip %.2f dB more", shift, mixGain.gainDb - voiceGain.gainDb))
        #expect(abs(shift) < 3)
    }
}
