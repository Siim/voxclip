import Foundation

/// The six analysis bands: band 0 below 150 Hz, then 150–400, 400–1000, 1000–2000, 2000–4000, and above 4000 Hz.
/// Each band is two biquad sections: a fourth-order Butterworth low-pass (band 0) or high-pass (band 5), and for the
/// middle bands a second-order Butterworth high-pass at the lower edge followed by a low-pass at the upper edge.
/// The level bands are low = band 0, middle = the sum of bands 1–4, high = band 5. Each band's power y² goes through a
/// one-pole low-pass at 25 Hz (y² smoothed: e += (1 − exp(−2π·25/rate))·(y² − e)) before the 10 ms means.
package enum MusicBands {
    package static let edges: [Double] = [150, 400, 1_000, 2_000, 4_000]
    package static let count = 6
    /// The band envelopes are low-passed here (one pole) before the 10 ms means; the whole level is not.
    package static let envelopeHz = 25.0

    /// The 12 sections in processing order (band 0 first, two per band).
    package static func sections(rate: Double) -> [MusicBiquad] {
        let q = MusicBiquad.butterworthQ, (q1, q2) = MusicBiquad.fourthOrderQ
        var result = [MusicBiquad.lowPass(edges[0], q: q1, rate: rate), MusicBiquad.lowPass(edges[0], q: q2, rate: rate)]
        for band in 1..<5 {
            result.append(MusicBiquad.highPass(edges[band - 1], q: q, rate: rate))
            result.append(MusicBiquad.lowPass(edges[band], q: q, rate: rate))
        }
        result.append(MusicBiquad.highPass(edges[4], q: q1, rate: rate))
        result.append(MusicBiquad.highPass(edges[4], q: q2, rate: rate))
        return result
    }
}

/// Stage A of the analysis: what is kept of the audio. Every analysis frame (10 ms, `hopFrames` samples) holds the mean
/// power of the channels (Σ x² over channels and samples / (channels × samples), as the app's music level measures it)
/// and the mean power of the mono sum (the mean of the channels) through each of the six bands. The audio itself is
/// never kept: 7 Float32 numbers per 10 ms, 2.8 kB a second, 5 MB for the longest track (30 minutes).
/// Made only by `MusicFeatureAccumulator.finish()` or by `init(validating…)`, so the analysis never sees a bad shape.
package struct MusicFeatures: Sendable, Equatable {
    package let sampleRate: Double
    package let hopFrames: Int
    /// Sample frames read.
    package let sampleFrames: Int
    package let whole: [Float]
    /// `MusicBands.count` lanes of the same length as `whole`.
    package let bands: [[Float]]
    /// The largest |sample| over every channel.
    package let peak: Float

    package var frameSeconds: Double { Double(hopFrames) / sampleRate }
    package var durationSeconds: Double { Double(sampleFrames) / sampleRate }
    package var frameCount: Int { whole.count }

    init(sampleRate: Double, hopFrames: Int, sampleFrames: Int, whole: [Float], bands: [[Float]], peak: Float) {
        self.sampleRate = sampleRate; self.hopFrames = hopFrames; self.sampleFrames = sampleFrames
        self.whole = whole; self.bands = bands; self.peak = peak
    }

    /// Lanes from elsewhere (stored vectors, a second implementation): every shape and number is checked first. The rate
    /// is 8–192 kHz, the hop is `hop(rate:)`, there are ⌈sampleFrames / hop⌉ frames in every lane, at most 30 minutes,
    /// and each power is finite, 0 or more and at most `maximumPower` (what a sample at +24 dBFS can give, with headroom
    /// for the filters' overshoot).
    package init(validating sampleRate: Double, hopFrames: Int, sampleFrames: Int, whole: [Float], bands: [[Float]], peak: Float) throws {
        guard sampleRate.isFinite, (MusicFeatureAccumulator.lowestRate...MusicFeatureAccumulator.highestRate).contains(sampleRate) else {
            throw MusicFactsError.invalidFormat("sample rate \(sampleRate)")
        }
        guard hopFrames == Self.hop(rate: sampleRate) else { throw MusicFactsError.invalidFormat("hop \(hopFrames) at \(sampleRate) Hz") }
        guard sampleFrames >= 0, Double(sampleFrames) <= ProjectMusic.maximumDuration * sampleRate else {
            throw MusicFactsError.invalidFormat("\(sampleFrames) sample frames")
        }
        let frames = (sampleFrames + hopFrames - 1) / hopFrames
        guard whole.count == frames, bands.count == MusicBands.count, bands.allSatisfy({ $0.count == frames }) else {
            throw MusicFactsError.invalidFormat("lanes of the wrong length")
        }
        func valid(_ value: Float) -> Bool { value.isFinite && value >= 0 && value <= Self.maximumPower }
        guard whole.allSatisfy(valid), bands.allSatisfy({ $0.allSatisfy(valid) }) else {
            throw MusicFactsError.invalidFormat("a lane value outside 0…\(Self.maximumPower)")
        }
        guard peak.isFinite, peak >= 0, Double(peak) <= MusicFeatureAccumulator.largestSample else {
            throw MusicFactsError.invalidFormat("peak \(peak)")
        }
        self.init(sampleRate: sampleRate, hopFrames: hopFrames, sampleFrames: sampleFrames, whole: whole, bands: bands, peak: peak)
    }

    /// The largest power a lane may hold: (+24 dBFS)² ≈ 251, twice over for the band filters' overshoot.
    package static let maximumPower: Float = 512

    /// The hop for a rate: round(rate × 0.01), halves up.
    /// Nil for a rate the measuring does not read (not a number, or outside 8–192 kHz), before any conversion.
    static func hop(rate: Double) -> Int? {
        guard rate.isFinite, rate >= MusicFeatureAccumulator.lowestRate, rate <= MusicFeatureAccumulator.highestRate else { return nil }
        return max(1, Int(EditingPrimitives.jsRound(rate * MusicFactsMethod.frameSeconds)))
    }
}

package enum MusicFactsError: Error, Sendable, Equatable, LocalizedError {
    case invalidFormat(String)
    case tooLong(seconds: Double)
    case unreadable(String)
    /// The file's digest is not the one the caller gave, before or after decoding: it changed or is another file.
    case notTheGivenFile

    package var errorDescription: String? {
        switch self {
        case .invalidFormat(let reason): "The audio format cannot be analysed: \(reason)."
        case .tooLong(let seconds): "The track is \(String(format: "%.1f", seconds / 60)) minutes long; music can be at most 30 minutes."
        case .unreadable(let reason): "The track cannot be read: \(reason)."
        case .notTheGivenFile: "The file is not the one asked for (its digest differs), or it changed while it was read."
        }
    }
}

/// Streams interleaved Float32 frames into `MusicFeatures` in constant memory apart from the feature lanes.
package struct MusicFeatureAccumulator: Sendable {
    package let sampleRate: Double
    package let channels: Int
    package let hopFrames: Int
    private var coefficients: [Double]
    private var state: [Double]
    /// Each band's y² through a one-pole low-pass at `MusicBands.envelopeHz` before the 10 ms mean, so partials beating
    /// inside a band (40–110 Hz) do not fold into the 10 ms frames as a slow fake pulse.
    private var envelope = [Double](repeating: 0, count: MusicBands.count)
    private let smoothing: Double
    private var bandSums = [Double](repeating: 0, count: MusicBands.count)
    private var wholeSum = 0.0
    private var filled = 0
    private var frames = 0
    private var peak: Float = 0
    private var whole: [Float] = []
    private var bands: [[Float]] = Array(repeating: [], count: MusicBands.count)
    /// At most 30 minutes of frames.
    package let maximumFrames: Int

    package static let lowestRate = 8_000.0
    package static let highestRate = 192_000.0
    /// +24 dBFS: a decoded sample beyond this is a broken file, not music.
    package static let largestSample = 15.848931924611133

    package init(sampleRate: Double, channels: Int, expectedSeconds: Double? = nil) throws {
        guard sampleRate.isFinite, sampleRate >= Self.lowestRate, sampleRate <= Self.highestRate else {
            throw MusicFactsError.invalidFormat("sample rate \(sampleRate)")
        }
        guard (1...8).contains(channels) else { throw MusicFactsError.invalidFormat("\(channels) channels") }
        self.sampleRate = sampleRate; self.channels = channels
        maximumFrames = Int(ProjectMusic.maximumDuration * sampleRate)
        guard let hop = MusicFeatures.hop(rate: sampleRate) else { throw MusicFactsError.invalidFormat("sample rate \(sampleRate)") }
        hopFrames = hop
        coefficients = MusicBands.sections(rate: sampleRate).flatMap { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }
        state = [Double](repeating: 0, count: 4 * 2 * MusicBands.count)
        smoothing = 1 - exp(-2 * Double.pi * MusicBands.envelopeHz / sampleRate)
        if let expectedSeconds, expectedSeconds.isFinite, expectedSeconds > 0 {
            let capacity = Int(min(expectedSeconds, ProjectMusic.maximumDuration) / MusicFactsMethod.frameSeconds) + 2
            whole.reserveCapacity(capacity)
            for band in bands.indices { bands[band].reserveCapacity(capacity) }
        }
    }

    package var secondsRead: Double { Double(frames) / sampleRate }

    package var framesRead: Int { frames }

    package mutating func append(_ samples: [Float]) throws {
        try samples.withUnsafeBufferPointer { try append($0) }
    }

    /// Adds whole interleaved frames. Throws, leaving the accumulator as it was, when the count is not a whole number of
    /// frames, a sample is not finite or beyond ±`largestSample`, or the track would pass 30 minutes.
    package mutating func append(_ samples: UnsafeBufferPointer<Float>) throws {
        guard samples.count % channels == 0 else { throw MusicFactsError.unreadable("a buffer ends inside a frame") }
        let count = samples.count / channels
        guard count > 0, let base = samples.baseAddress else { return }
        guard count <= maximumFrames - frames else { throw MusicFactsError.tooLong(seconds: Double(frames + count) / sampleRate) }
        let limit = Float(Self.largestSample)
        for sample in samples where !(abs(sample) <= limit) {
            throw MusicFactsError.unreadable(sample.isFinite ? "a sample is beyond +24 dBFS" : "a sample is not a number")
        }
        let channels = self.channels, hop = hopFrames, scale = 1 / Double(channels), alpha = smoothing
        var wholeSum = self.wholeSum, filled = self.filled, peak = Double(self.peak)
        var sums = (bandSums[0], bandSums[1], bandSums[2], bandSums[3], bandSums[4], bandSums[5])
        coefficients.withUnsafeBufferPointer { coefficientBuffer in
            state.withUnsafeMutableBufferPointer { stateBuffer in
              envelope.withUnsafeMutableBufferPointer { envelopeBuffer in
                let c = coefficientBuffer.baseAddress!, s = stateBuffer.baseAddress!, e = envelopeBuffer.baseAddress!
                var input = base
                for _ in 0..<count {
                    var mono = 0.0, power = 0.0
                    for _ in 0..<channels {
                        let value = Double(input.pointee)
                        mono += value; power += value * value
                        let magnitude = abs(value)
                        if magnitude > peak { peak = magnitude }
                        input += 1
                    }
                    mono *= scale
                    wholeSum += power * scale
                    var band = 0
                    while band < MusicBands.count {
                        var y = mono
                        var section = 2 * band
                        let end = section + 2
                        while section < end {
                            let k = c + 5 * section, h = s + 4 * section
                            let out = k[0] * y + k[1] * h[0] + k[2] * h[1] - k[3] * h[2] - k[4] * h[3]
                            h[1] = h[0]; h[0] = y; h[3] = h[2]; h[2] = out
                            y = out
                            section += 1
                        }
                        e[band] += alpha * (y * y - e[band])
                        let energy = e[band]
                        switch band {
                        case 0: sums.0 += energy
                        case 1: sums.1 += energy
                        case 2: sums.2 += energy
                        case 3: sums.3 += energy
                        case 4: sums.4 += energy
                        default: sums.5 += energy
                        }
                        band += 1
                    }
                    filled += 1
                    if filled == hop {
                        let divisor = Double(hop)
                        whole.append(Float(wholeSum / divisor))
                        bands[0].append(Float(sums.0 / divisor)); bands[1].append(Float(sums.1 / divisor))
                        bands[2].append(Float(sums.2 / divisor)); bands[3].append(Float(sums.3 / divisor))
                        bands[4].append(Float(sums.4 / divisor)); bands[5].append(Float(sums.5 / divisor))
                        wholeSum = 0; sums = (0, 0, 0, 0, 0, 0); filled = 0
                    }
                }
              }
            }
        }
        frames += count
        self.wholeSum = wholeSum; self.filled = filled; self.peak = Float(peak)
        bandSums = [sums.0, sums.1, sums.2, sums.3, sums.4, sums.5]
    }

    /// The features; a trailing partial frame is kept as the mean of the samples it has.
    package func finish() -> MusicFeatures {
        var whole = self.whole, bands = self.bands
        if filled > 0 {
            let divisor = Double(filled)
            whole.append(Float(wholeSum / divisor))
            for band in 0..<MusicBands.count { bands[band].append(Float(bandSums[band] / divisor)) }
        }
        return MusicFeatures(sampleRate: sampleRate, hopFrames: hopFrames, sampleFrames: frames, whole: whole, bands: bands, peak: peak)
    }
}
