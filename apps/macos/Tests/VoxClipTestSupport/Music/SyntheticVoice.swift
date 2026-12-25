import Foundation
import VoxClipCore

/// A speech-like test signal at 48 kHz mono: syllables of a glottal pulse train (110–150 Hz) through three formants,
/// some fricatives, words and phrases with pauses, scaled so its speech level (the app's MusicMix measure) is
/// `speechDb`. Words start at `wordStarts`, so tests can put a sound on a word.
package struct SyntheticVoice: Sendable {
    package let samples: [Float]
    package let wordStarts: [Double]
    package let speechDb: Double

    package init(seconds: Double = 12, speechDb: Double = -20, seed: UInt64 = 5) {
        let rate = 48_000.0
        let count = Int(seconds * rate)
        var signal = [Double](repeating: 0, count: count)
        var random = SyntheticHash(seed: seed)
        var words: [Double] = []
        var t = 0.3
        var pulsePhase = 0.0
        while t < seconds - 0.6 {
            words.append(t)
            let syllables = 1 + Int(random.unit() * 3)
            for _ in 0..<syllables {
                let length = 0.12 + 0.16 * random.unit()
                let voiced = random.unit() > 0.2
                let pitch = 110 + 40 * random.unit()
                let formants = [(500 + 300 * random.unit(), 5.0, 1.0), (1_100 + 700 * random.unit(), 8.0, 0.5), (2_500.0, 10.0, 0.25)]
                let filters = formants.map { MusicBiquad.bandPass($0.0, q: $0.1, rate: rate) }
                var states = [MusicBiquadState](repeating: MusicBiquadState(), count: 3)
                var highState = MusicBiquadState()
                let fricative = MusicBiquad.highPass(3_000, q: MusicBiquad.butterworthQ, rate: rate)
                let start = Int(t * rate), end = min(count, Int((t + length) * rate))
                var previous = 0.0
                for index in start..<max(start, end) {
                    let local = Double(index - start) / rate
                    let envelope = min(1, local / 0.015) * min(1, (length - local) / 0.04)
                    var value: Double
                    if voiced {
                        let frequency = pitch * (1 + 0.08 * sin(2 * .pi * 3 * local))
                        pulsePhase += frequency / rate
                        if pulsePhase >= 1 { pulsePhase -= 1 }
                        let flow = pulsePhase < 0.6 ? pow(sin(.pi * pulsePhase / 0.6), 2) : 0
                        let source = flow - 0.97 * previous
                        previous = flow
                        value = 0
                        for band in 0..<3 { value += formants[band].2 * states[band].run(source, filters[band]) }
                    } else {
                        value = 0.3 * highState.run(random.unit() * 2 - 1, fricative)
                    }
                    signal[index] += value * envelope
                }
                t += length + 0.02
            }
            t += random.unit() < 0.25 ? 0.45 + 0.3 * random.unit() : 0.06 + 0.14 * random.unit()
        }
        var floats = signal.map { Float($0) }
        let measured = SyntheticVoice.speechLevelDb(floats, rate: rate) ?? -100
        let scale = Float(pow(10, (speechDb - measured) / 20))
        for index in floats.indices { floats[index] *= scale }
        samples = floats
        wordStarts = words
        self.speechDb = SyntheticVoice.speechLevelDb(floats, rate: rate) ?? speechDb
    }

    /// The voice in both channels.
    package var stereo: [Float] {
        var result = [Float](repeating: 0, count: samples.count * 2)
        for index in samples.indices { result[2 * index] = samples[index]; result[2 * index + 1] = samples[index] }
        return result
    }
}

extension SyntheticVoice {
    /// The app's speech level of mono samples (MusicMix: 10 ms levels, speech activity, power mean over speech).
    static func speechLevelDb(_ mono: [Float], rate: Double) -> Double? {
        let levels = MusicMix.frameLevels(mono, sampleRate: rate)
        return MusicMix.speechLevelDb(levels: levels, activity: MusicMix.speechActivity(levels: levels))
    }
}
