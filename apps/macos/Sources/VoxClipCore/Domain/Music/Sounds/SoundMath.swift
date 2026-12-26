import Foundation

/// SplitMix64: the noise source, integer arithmetic only, so C# produces the same sequence bit for bit.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [−1, 1): the top 53 bits as a fraction, times 2, minus 1.
    mutating func uniform() -> Double { Double(next() >> 11) * 0x1.0p-53 * 2 - 1 }
}

/// Peak and loudness of a stereo buffer, by the app's definitions: the sample peak, the BS.1770-4 Annex 2 true peak
/// (4× interpolation, silence before and after), and the K-weighted loudness over the whole buffer without gating
/// (−0.691 + 10·log10 of the channels' summed mean squares; a short sound has no gated loudness).
package struct SoundLevels: Codable, Sendable, Equatable {
    package var samplePeakDbfs: Double?
    package var truePeakDbtp: Double?
    package var loudnessLufs: Double?

    /// Reads the interleaved buffer in place (no per-channel copies).
    package static func measure(_ interleaved: [Float], rate: Int = 48_000) -> SoundLevels {
        let frames = interleaved.count / 2
        guard frames > 0 else { return SoundLevels(samplePeakDbfs: nil, truePeakDbtp: nil, loudnessLufs: nil) }
        var samplePeak = 0.0, energy = 0.0
        let (shelf, highPass) = MusicBiquad.kWeighting(sampleRate: rate)
        let truePeak = interleaved.withUnsafeBufferPointer { buffer -> Double in
            for channel in 0..<2 {
                var s = MusicBiquadState(), h = MusicBiquadState()
                var index = channel
                while index < 2 * frames {
                    let x = Double(buffer[index])
                    samplePeak = max(samplePeak, abs(x))
                    let y = h.run(s.run(x, shelf), highPass)
                    energy += y * y
                    index += 2
                }
            }
            return Self.truePeak(UnsafeBufferPointer(rebasing: buffer[0..<(2 * frames)]), channels: 2)
        }
        func db(_ value: Double) -> Double? { value > 0 ? Levels.round(20 * log10(value), 2) : nil }
        let loudness = energy > 0 ? Levels.round(-0.691 + 10 * log10(energy / Double(frames)), 2) : nil
        return SoundLevels(samplePeakDbfs: db(samplePeak), truePeakDbtp: db(max(samplePeak, truePeak)), loudnessLufs: loudness)
    }

    /// The largest Σ|tap| of a phase: no interpolated value exceeds it times the largest input it reads.
    static let phaseGain: Double = (0..<4).map { phase in (0..<12).reduce(0.0) { $0 + abs(VoiceLabLoudness.truePeakTaps[phase * 12 + $1]) } }.max()!

    /// The true peak, linear, of interleaved samples (silence before and after each channel), read in place. Blocks of 64
    /// outputs whose inputs cannot beat the peak so far (largest input × `phaseGain`) are skipped, which leaves the maximum
    /// unchanged.
    static func truePeak<T: BinaryFloatingPoint>(_ samples: UnsafeBufferPointer<T>, channels: Int) -> Double {
        let count = samples.count / channels
        var peak = 0.0
        @inline(__always) func x(_ channel: Int, _ index: Int) -> Double {
            // index runs over the padded lane: 11 zeros, the samples, 11 zeros.
            let frame = index - 11
            return frame >= 0 && frame < count ? Double(samples[frame * channels + channel]) : 0
        }
        for frame in 0..<count { for channel in 0..<channels { peak = max(peak, abs(Double(samples[frame * channels + channel]))) } }
        VoiceLabLoudness.truePeakTaps.withUnsafeBufferPointer { taps in
            let c = taps.baseAddress!
            for channel in 0..<channels {
                var block = 11
                while block < count + 22 {
                    let end = min(count + 22, block + 64)
                    var largest = 0.0
                    for index in (block - 11)..<end { largest = max(largest, abs(x(channel, index))) }
                    if largest * phaseGain > peak {
                        for index in block..<end {
                            for phase in 0..<4 {
                                var sum = 0.0
                                for tap in 0..<12 { sum += c[12 * phase + tap] * x(channel, index - tap) }
                                peak = max(peak, abs(sum))
                            }
                        }
                    }
                    block = end
                }
            }
        }
        return peak
    }
}
