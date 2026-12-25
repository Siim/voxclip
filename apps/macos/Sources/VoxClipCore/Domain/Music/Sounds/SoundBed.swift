import Foundation

/// One built-in sound on the timeline.
package struct SoundPlacement: Codable, Sendable, Equatable {
    package var sound: SoundSettings
    /// Where the sound starts, seconds of the bed.
    package var startSeconds: Double
    /// Extra gain, dB (`SoundBed.gainRange`).
    package var gainDb: Double

    package init(_ sound: SoundSettings, at startSeconds: Double, gainDb: Double = 0) {
        self.sound = sound; self.startSeconds = startSeconds; self.gainDb = gainDb
    }

    /// A sound that ends exactly at `endSeconds` (a riser into a drop): its last sample is the frame before
    /// round(endSeconds × 48000). Throws `invalidFormat` for a time outside `SoundBed.timeRange`.
    package static func ending(_ sound: SoundSettings, at endSeconds: Double, gainDb: Double = 0) throws -> SoundPlacement {
        guard endSeconds.isFinite, SoundBed.timeRange.contains(endSeconds) else { throw MusicFactsError.invalidFormat("sound end \(endSeconds) s") }
        let frames = sound.clamped.frames
        let end = Int(EditingPrimitives.jsRound(endSeconds * BuiltInSounds.rate))
        return SoundPlacement(sound, at: Double(end - frames) / BuiltInSounds.rate, gainDb: gainDb)
    }
}

package struct SoundBedResult: Sendable, Equatable {
    /// Interleaved stereo Float32 at 48 kHz, never clamped: values beyond ±1 are kept and reported.
    package let samples: [Float]
    package let levels: SoundLevels
    /// Placements cut at the bed's start or end (with a 1 ms / 5 ms fade at the cut; one that keeps fewer than two
    /// frames is dropped).
    package let trimmed: [Int]
    /// Placements wholly outside the bed: never made.
    package let skipped: [Int]
    /// How far the true peak (or the sample peak, if higher) is over 0 dBFS, dB; nil when it is not over.
    package let overFullScaleDb: Double?
    package var frames: Int { samples.count / 2 }
}

/// Lays sounds on a timeline and mixes them into one bed (README "Sounds").
package enum SoundBed {
    /// The speech level the default sound peaks are set for: the app's fallback speech level, dBFS RMS.
    package static let referenceSpeechDb = -20.0
    package static let maximumSeconds = 180.0
    package static let maximumPlacements = 100
    package static let timeRange = -3_600.0...3_600.0
    package static let gainRange = -60.0...24.0
    package static let speechRange = -80.0...0.0

    /// Each placement starts at frame round(start × 48000), halves up, and is added at its gain. With `speechDb` (the
    /// clip's measured speech level, as `MusicMix.speechLevelDb` gives it) every sound moves with the voice:
    /// + (speechDb − referenceSpeechDb) dB, so a quiet recording gets quieter sounds and the relation stays.
    /// Throws `invalidFormat` for a bed longer than 3 minutes, more than 100 placements, or a start, gain or speech
    /// level outside its range; `CancellationError` when cancelled.
    package static func render(_ placements: [SoundPlacement], lengthSeconds: Double, speechDb: Double? = nil) throws -> SoundBedResult {
        guard lengthSeconds.isFinite, lengthSeconds > 0, lengthSeconds <= maximumSeconds else {
            throw MusicFactsError.invalidFormat("a sound bed of \(lengthSeconds) s (0 to \(Int(maximumSeconds)) s)")
        }
        guard placements.count <= maximumPlacements else { throw MusicFactsError.invalidFormat("\(placements.count) sounds (at most \(maximumPlacements))") }
        for placement in placements {
            guard placement.startSeconds.isFinite, timeRange.contains(placement.startSeconds) else {
                throw MusicFactsError.invalidFormat("a sound starting at \(placement.startSeconds) s")
            }
            guard placement.gainDb.isFinite, gainRange.contains(placement.gainDb) else { throw MusicFactsError.invalidFormat("a sound gain of \(placement.gainDb) dB") }
        }
        if let speechDb { guard speechDb.isFinite, speechRange.contains(speechDb) else { throw MusicFactsError.invalidFormat("speech level \(speechDb) dBFS") } }
        let count = Int(EditingPrimitives.jsRound(lengthSeconds * BuiltInSounds.rate))
        var mix = [Float](repeating: 0, count: 2 * count)
        var cache: [SoundSettings: SynthesizedSound] = [:]
        var trimmed: [Int] = [], skipped: [Int] = []
        let follow = speechDb.map { $0 - referenceSpeechDb } ?? 0
        for (number, placement) in placements.enumerated() {
            try Task.checkCancellation()
            let settings = placement.sound.clamped
            let start = Int(EditingPrimitives.jsRound(placement.startSeconds * BuiltInSounds.rate))
            let frames = settings.frames
            let first = max(0, -start), last = min(frames, count - start)
            guard first < last else { skipped.append(number); continue }
            let cutStart = first > 0, cutEnd = last < frames
            if (cutStart || cutEnd) && last - first < 2 { trimmed.append(number); continue }
            let sound = cache[settings] ?? BuiltInSounds.make(settings)
            cache[settings] = sound
            let gain = pow(10, (placement.gainDb + follow) / 20)
            let kept = last - first
            let fadeIn = cutStart ? max(1, min(kept / 2, 48)) : 0, fadeOut = cutEnd ? max(1, min(kept / 2, 240)) : 0
            if cutStart || cutEnd { trimmed.append(number) }
            sound.samples.withUnsafeBufferPointer { source in
                mix.withUnsafeMutableBufferPointer { target in
                    for frame in first..<last {
                        let j = frame - first, k = last - 1 - frame
                        var weight = gain
                        if j < fadeIn { weight *= 0.5 - 0.5 * cos(Double.pi * Double(j) / Double(fadeIn)) }
                        if k < fadeOut { weight *= 0.5 - 0.5 * cos(Double.pi * Double(k) / Double(fadeOut)) }
                        let at = 2 * (start + frame)
                        target[at] += Float(Double(source[2 * frame]) * weight)
                        target[at + 1] += Float(Double(source[2 * frame + 1]) * weight)
                    }
                }
            }
        }
        try Task.checkCancellation()
        let levels = SoundLevels.measure(mix)
        let over = max(levels.truePeakDbtp ?? -.infinity, levels.samplePeakDbfs ?? -.infinity)
        return SoundBedResult(samples: mix, levels: levels, trimmed: trimmed, skipped: skipped, overFullScaleDb: over > 0 ? over : nil)
    }
}
