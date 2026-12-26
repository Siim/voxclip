import Foundation

/// The six built-in sounds, made by code at 48 kHz stereo. Nothing recorded or downloaded.
package enum BuiltInSound: String, Codable, Sendable, CaseIterable {
    case hit, riser, whoosh, tick, pop, chime

    /// Default length and the lengths allowed.
    package var defaultSeconds: Double {
        switch self {
        case .hit: 1.2
        case .riser: 2.0
        case .whoosh: 0.45
        case .tick: 0.03
        case .pop: 0.12
        case .chime: 2.2
        }
    }

    package var lengthRange: ClosedRange<Double> {
        switch self {
        case .hit: 0.3...4
        case .riser: 0.25...30
        case .whoosh: 0.15...3
        case .tick: 0.01...0.15
        case .pop: 0.05...0.5
        case .chime: 0.5...6
        }
    }

    /// The default true peak in dBTP, set for a voice whose speech sits at −20 dBFS RMS (the app's fallback speech level):
    /// restrained, so they sit under the voice.
    package var defaultPeakDb: Double {
        switch self {
        case .hit: -12
        case .riser: -18
        case .whoosh: -21
        case .tick: -24
        case .pop: -21
        case .chime: -22
        }
    }

    var seed: UInt64 {
        switch self {
        case .hit: 0x6869_7400
        case .riser: 0x7269_7365
        case .whoosh: 0x7768_6F6F
        case .tick: 0x7469_636B
        case .pop: 0x706F_7000
        case .chime: 0x6368_696D
        }
    }
}

/// The values that matter for one sound. Out-of-range values are clamped, so every settings value makes a sound.
package struct SoundSettings: Codable, Sendable, Equatable, Hashable {
    package var kind: BuiltInSound
    package var lengthSeconds: Double
    /// 0 dark … 1 bright.
    package var brightness: Double
    /// Semitones from the sound's own pitch, −12…12.
    package var pitchSemitones: Double
    /// −1 left … 1 right, equal power.
    package var pan: Double
    /// The sound's true peak, dBTP, −60…−1.
    package var peakDb: Double
    /// Another noise pattern for the same values.
    package var variation: Int

    package init(_ kind: BuiltInSound, lengthSeconds: Double? = nil, brightness: Double = 0.5, pitchSemitones: Double = 0,
                pan: Double = 0, peakDb: Double? = nil, variation: Int = 0) {
        self.kind = kind; self.lengthSeconds = lengthSeconds ?? kind.defaultSeconds; self.brightness = brightness
        self.pitchSemitones = pitchSemitones; self.pan = pan; self.peakDb = peakDb ?? kind.defaultPeakDb; self.variation = variation
    }

    /// The frames the sound has: round(clamped length × 48000), at least 2.
    package var frames: Int { max(2, Int(EditingPrimitives.jsRound(clamped.lengthSeconds * BuiltInSounds.rate))) }

    /// The values the synthesis uses.
    package var clamped: SoundSettings {
        var result = self
        result.lengthSeconds = lengthSeconds.isFinite ? min(kind.lengthRange.upperBound, max(kind.lengthRange.lowerBound, lengthSeconds)) : kind.defaultSeconds
        result.brightness = brightness.isFinite ? min(1, max(0, brightness)) : 0.5
        result.pitchSemitones = pitchSemitones.isFinite ? min(12, max(-12, pitchSemitones)) : 0
        result.pan = pan.isFinite ? min(1, max(-1, pan)) : 0
        result.peakDb = peakDb.isFinite ? min(-1, max(-60, peakDb)) : kind.defaultPeakDb
        return result
    }
}

package struct SynthesizedSound: Sendable, Equatable {
    package let settings: SoundSettings
    /// Interleaved stereo Float32 at 48 kHz; the first and last frames are exactly 0.
    package let samples: [Float]
    package let levels: SoundLevels
    package var frames: Int { samples.count / 2 }
    package var seconds: Double { Double(frames) / BuiltInSounds.rate }
}

/// The recipes (README "Sounds"). Each is built in Float64 from closed-form tones and SplitMix64 noise through RBJ
/// biquads, high-passed at 25 Hz (no DC), faded in over 1 ms and out over 5 ms with raised cosines (so the first and last
/// samples are 0), scaled to its true peak and rounded to Float32.
package enum BuiltInSounds {
    package static let rate = 48_000.0

    /// The noise source's seed: the sound's own, varied by `variation` (integer arithmetic only).
    static func seed(_ values: SoundSettings) -> UInt64 { values.kind.seed ^ (UInt64(UInt32(truncatingIfNeeded: values.variation)) &* 0x1_0000_0001) }

    /// The first `count` raw SplitMix64 values a sound's noise starts from, for a second implementation to match.
    package static func noiseSequence(_ settings: SoundSettings, count: Int) -> [UInt64] {
        var noise = SplitMix64(seed: seed(settings.clamped))
        return (0..<max(0, min(count, 64))).map { _ in noise.next() }
    }

    package static func make(_ settings: SoundSettings) -> SynthesizedSound {
        let values = settings.clamped
        let samples = samples(values)
        return SynthesizedSound(settings: values, samples: samples, levels: SoundLevels.measure(samples))
    }

    /// The sound's samples alone, as `make` has them, without measuring its levels: a preview or export only mixes them
    /// (package 6c, decision 4).
    package static func samples(_ settings: SoundSettings) -> [Float] {
        let values = settings.clamped
        let count = values.frames
        var noise = SplitMix64(seed: seed(values))
        let pitch = pow(2, values.pitchSemitones / 12)
        let brightness = values.brightness
        var left = [Double](repeating: 0, count: count), right = [Double](repeating: 0, count: count)
        let (centreLeft, centreRight) = panGains(values.pan)

        switch values.kind {
        case .hit:
            let base = 45 * pitch, scale = 1.2 / values.lengthSeconds
            var clickFilter = MusicBiquadState(), airFilter = MusicBiquadState()
            let click = MusicBiquad.lowPass(2_000 + 4_000 * brightness, q: MusicBiquad.butterworthQ, rate: rate)
            let air = MusicBiquad.highPass(2_500, q: MusicBiquad.butterworthQ, rate: rate)
            for index in 0..<count {
                let t = Double(index) / rate
                let phase = 2 * Double.pi * (base * t + 70 / 16 * (1 - exp(-16 * t)))
                let thump = sin(phase) * exp(-3.2 * t * scale)
                let clickNoise = clickFilter.run(noise.uniform(), click) * exp(-90 * t) * (0.5 + 0.6 * brightness)
                let airNoise = airFilter.run(noise.uniform(), air) * exp(-6 * t * scale) * (0.06 + 0.12 * brightness)
                let value = thump + clickNoise + airNoise
                left[index] = value * centreLeft; right[index] = value * centreRight
            }
        case .riser:
            let top = 2_000 + 6_000 * brightness
            var filter = MusicBiquadState(), coefficients = MusicBiquad.bandPass(300, q: 1.2, rate: rate)
            var phase1 = 0.0, phase2 = 0.0
            for index in 0..<count {
                let u = Double(index) / Double(count)
                if index % 16 == 0 { coefficients = MusicBiquad.bandPass(300 * pow(top / 300, u), q: 1.2, rate: rate) }
                let band = filter.run(noise.uniform(), coefficients)
                let frequency = 110 * pitch * pow(2, 2.4 * u)
                phase1 += 2 * Double.pi * frequency / rate
                phase2 += 2 * Double.pi * 1.5 * frequency / rate
                let value = (0.9 * band + 0.35 * sin(phase1) + 0.2 * sin(phase2)) * pow(u, 2.2)
                left[index] = value * centreLeft; right[index] = value * centreRight
            }
        case .whoosh:
            let high = (1_200 + 3_000 * brightness) * pitch, low = 400 * pitch
            var filter = MusicBiquadState(), coefficients = MusicBiquad.bandPass(low, q: 0.9, rate: rate)
            for index in 0..<count {
                let u = Double(index) / Double(count)
                if index % 16 == 0 { coefficients = MusicBiquad.bandPass(low + (high - low) * sin(Double.pi * u), q: 0.9, rate: rate) }
                let envelope = pow(sin(Double.pi * u), 2)
                let value = filter.run(noise.uniform(), coefficients) * envelope
                let (gainLeft, gainRight) = panGains(min(1, max(-1, values.pan + 0.35 * (2 * u - 1))))
                left[index] = value * gainLeft; right[index] = value * gainRight
            }
        case .tick:
            let scale = 0.03 / values.lengthSeconds
            var filter = MusicBiquadState()
            let air = MusicBiquad.highPass(2_000 + 4_000 * brightness, q: MusicBiquad.butterworthQ, rate: rate)
            for index in 0..<count {
                let t = Double(index) / rate
                let value = filter.run(noise.uniform(), air) * exp(-220 * t * scale)
                    + 0.4 * sin(2 * Double.pi * 1_900 * pitch * t) * exp(-180 * t * scale)
                left[index] = value * centreLeft; right[index] = value * centreRight
            }
        case .pop:
            let base = 620 * pitch, scale = 0.12 / values.lengthSeconds
            for index in 0..<count {
                let t = Double(index) / rate
                let phase = 2 * Double.pi * base * (t + 0.8 / 60 * (1 - exp(-60 * t)))
                let value = (sin(phase) + 0.3 * brightness * sin(2 * phase)) * exp(-42 * t * scale)
                left[index] = value * centreLeft; right[index] = value * centreRight
            }
        case .chime:
            let root = 523.25 * pitch, scale = 2.2 / values.lengthSeconds
            for (note, ratio) in [1.0, 1.5, 2.0].enumerated() {
                let start = Int(EditingPrimitives.jsRound(0.06 * Double(note) * rate))
                let frequency = root * ratio
                let (gainLeft, gainRight) = panGains(min(1, max(-1, values.pan + 0.4 * Double(note - 1))))
                guard start < count else { continue }
                for index in start..<count {
                    let t = Double(index - start) / rate
                    let value = (sin(2 * Double.pi * frequency * t) * exp(-2.6 * t * scale)
                        + 0.25 * brightness * sin(4 * Double.pi * frequency * t) * exp(-5 * t * scale)) / 3
                    left[index] += value * gainLeft; right[index] += value * gainRight
                }
            }
        }

        finish(&left, &right)
        var interleaved = [Double](repeating: 0, count: 2 * count)
        for index in 0..<count { interleaved[2 * index] = left[index]; interleaved[2 * index + 1] = right[index] }
        let peak = interleaved.withUnsafeBufferPointer { SoundLevels.truePeak($0, channels: 2) }
        let scale = peak > 0 ? pow(10, values.peakDb / 20) / peak : 0
        var samples = [Float](repeating: 0, count: 2 * count)
        for index in 0..<count {
            samples[2 * index] = Float(left[index] * scale)
            samples[2 * index + 1] = Float(right[index] * scale)
        }
        return samples
    }

    /// Equal-power pan, 1 per channel at the centre.
    static func panGains(_ pan: Double) -> (Double, Double) {
        let angle = (pan + 1) * Double.pi / 4
        return (cos(angle) * 2.0.squareRoot(), sin(angle) * 2.0.squareRoot())
    }

    /// High-pass at 25 Hz (both channels), then the raised-cosine edges.
    static func finish(_ left: inout [Double], _ right: inout [Double]) {
        let blocker = MusicBiquad.highPass(25, q: MusicBiquad.butterworthQ, rate: rate)
        for lane in [0, 1] {
            var state = MusicBiquadState()
            if lane == 0 { for index in left.indices { left[index] = state.run(left[index], blocker) } }
            else { for index in right.indices { right[index] = state.run(right[index], blocker) } }
        }
        let count = left.count
        let fadeIn = min(count / 2, Int(EditingPrimitives.jsRound(0.001 * rate)))
        let fadeOut = min(count / 2, Int(EditingPrimitives.jsRound(0.005 * rate)))
        edges(&left, fadeIn: fadeIn, fadeOut: fadeOut)
        edges(&right, fadeIn: fadeIn, fadeOut: fadeOut)
    }

    /// w(j) = ½ − ½·cos(π·j / n) for the j-th sample from either edge: 0 on the edge sample itself.
    static func edges(_ lane: inout [Double], fadeIn: Int, fadeOut: Int) {
        let count = lane.count
        guard count > 0 else { return }
        for j in 0..<max(1, fadeIn) where j < count { lane[j] *= fadeIn > 0 ? 0.5 - 0.5 * cos(Double.pi * Double(j) / Double(fadeIn)) : 0 }
        for j in 0..<max(1, fadeOut) where j < count { lane[count - 1 - j] *= fadeOut > 0 ? 0.5 - 0.5 * cos(Double.pi * Double(j) / Double(fadeOut)) : 0 }
    }
}
