@preconcurrency import AVFoundation
import Foundation
import Synchronization
import VoxClipCore

/// Keeps the rendered effects track on disk while a preview or export reads it, and removes it afterwards.
public final class EffectAudioLease: Sendable {
    public let url: URL
    public let frames: Int
    init(url: URL, frames: Int) { self.url = url; self.frames = frames }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

/// The audio half of a render's effects (ai.md §18.5) and its freeze frames. Bleeps and mutes silence the voice over
/// their words' exact output bounds, ramping over `ClipEffect.bleepRampSeconds` outside them; a bleep's 1 kHz tone is the
/// complement of that ramp, so the voice and the tone cross-fade without a click. Sound effects play at their start with
/// their own gain. Tones and sounds go to one 48 kHz stereo float track beside the voice, as the music bed does, so preview
/// and export mix the same audio.
enum EffectAudio {
    static let rate = 48_000.0
    #if DEBUG
    /// Called as each generated sound is made, with its settings (tests).
    static let making = Mutex<(@Sendable (SoundSettings) -> Void)?>(nil)
    #endif

    /// The output ranges (seconds) a bleep or mute silences in `request`, in order.
    static func silencedRanges(_ request: RenderRequest) -> [ClosedRange<Double>] {
        guard let input = request.effects else { return [] }
        let timeline = request.timeline
        return input.audio.filter(\.kind.usesWords).compactMap { effect in
            let start = timeline.mapTime(effect.start), end = timeline.mapEndTime(effect.end)
            return end > start ? start...end : nil
        }.sorted { $0.lowerBound < $1.lowerBound }
    }

    /// The voice's gain at output second `time` under `ranges`: 0 inside, a linear ramp over `bleepRampSeconds` outside.
    static func voiceGain(at time: Double, ranges: [ClosedRange<Double>]) -> Double {
        let ramp = ClipEffect.bleepRampSeconds
        var gain = 1.0
        for range in ranges {
            if range.contains(time) { return 0 }
            if time < range.lowerBound, range.lowerBound - time < ramp { gain = min(gain, (range.lowerBound - time) / ramp) }
            if time > range.upperBound, time - range.upperBound < ramp { gain = min(gain, (time - range.upperBound) / ramp) }
        }
        return gain
    }

    /// A freeze as the composition applied it: over `edited` (seconds of the edited timeline, before the clip's speed) the
    /// picture of source time `picture`, the freeze's start.
    struct Hold: Sendable, Equatable {
        let edited: Range<Double>
        let picture: Double
    }

    /// The samples of each built-in sound in `settings`, made once each, one after another, off the caller's actor (a
    /// preview builds on the main actor). Stop ends it between two sounds.
    @concurrent static func make(_ settings: Set<SoundSettings>) async throws -> [SoundSettings: [Float]] {
        var made: [SoundSettings: [Float]] = [:]
        for values in settings {
            try Task.checkCancellation()
            #if DEBUG
            making.withLock { $0 }?(values)
            #endif
            made[values] = BuiltInSounds.samples(values)
        }
        return made
    }

    /// Replaces the picture over each freeze's output range with its first frame held, leaving the voice untouched, and
    /// returns the holds it applied, in that order (second review, C): a freeze no longer than a frame is left out, one
    /// ends where the next recording starts, and a later one lies over an earlier one. The person masks read these, so
    /// a mask is always of the picture the video holds.
    @discardableResult
    static func freeze(_ request: RenderRequest, video: AVMutableCompositionTrack, sources: [String: CompositionRecording],
                       primaryKey: String, videoSpans: [CompositionVideoSpan], duration: CMTime) throws -> [Hold] {
        guard let freezes = request.effects?.freezes, !freezes.isEmpty else { return [] }
        var holds: [Hold] = []
        let timeline = request.timeline
        for effect in freezes.sorted(by: { $0.start < $1.start }) {
            let start = CMTime(seconds: timeline.mapTime(effect.start), preferredTimescale: 600_000)
            let index = videoSpans.firstIndex { $0.output.containsTime(start) }
            let span = index.map { videoSpans[$0] }
            guard let recording = sources[span?.recordingKey ?? primaryKey] else { continue }
            let frame = recording.frameDuration
            let boundary = index.flatMap { index in
                videoSpans.dropFirst(index + 1).first { $0.recordingKey != span?.recordingKey }?.output.start
            }
            let end = min(duration, boundary ?? duration,
                CMTime(seconds: timeline.mapEndTime(effect.end), preferredTimescale: 600_000))
            guard end - start > frame else { continue }
            let offset = Double(span?.recordingOffset ?? 0) / timeline.sampleRate
            let held = CMTime(seconds: effect.start - offset, preferredTimescale: 600_000)
            let videoRange = recording.videoRange
            let source = CMTimeRange(start: max(videoRange.start, min(held, videoRange.end - frame)), duration: frame)
            let range = CMTimeRange(start: start, end: end)
            video.removeTimeRange(range)
            try video.insertTimeRange(source, of: recording.video, at: start)
            video.scaleTimeRange(CMTimeRange(start: start, duration: frame), toDuration: range.duration)
            holds.append(Hold(edited: start.seconds..<end.seconds, picture: effect.start))
        }
        return holds
    }

    /// The effects track for `request`, or nil when it has no bleep tone or sound inside the output. `speechDb` is the
    /// voice's speech level a music bed measured (`MusicBedLease.speechDb`), when the render has one.
    static func stage(_ request: RenderRequest, durationSeconds: Double, scratchRoot: URL, speechDb: Double? = nil,
                      isolation: isolated (any Actor)? = #isolation) async throws -> EffectAudioLease? {
        guard let input = request.effects, durationSeconds > 0 else { return nil }
        let timeline = request.timeline, speed = request.speedTiming
        // `durationSeconds` is the rendered length: a clip's speed (design.md §6.9) moves a tone's bounds and a sound's
        // start with the voice, and neither is resampled, so both keep their pitch.
        func mapTime(_ source: Double) -> Double { speed.rendered(timeline.mapTime(source)) }
        let outputFrames = Int((durationSeconds * rate).rounded())
        let tones = input.audio.filter { $0.kind == .bleep }.compactMap { effect -> ClosedRange<Double>? in
            let start = mapTime(effect.start), end = speed.rendered(timeline.mapEndTime(effect.end))
            return end > start ? start...end : nil
        }
        // A sound VoxClip makes (package 6c) is made in memory from its settings, once per setting and off the caller's
        // actor, and from then on is a file's samples: placed, cut, faded and at its gain the same way. Its default peak
        // sits under a voice at −20 dBFS; a voice the music bed measured moves it by the difference (no other measuring).
        // Only sounds that start inside the output are made (review of 6c): one past the end costs nothing.
        let playing = input.audio.filter { $0.kind == .sound && Int((mapTime($0.start) * rate).rounded()) < outputFrames }
        let made = try await make(Set(playing.compactMap { $0.sound?.builtIn }))
        let follow = speechDb.flatMap { SoundBed.speechRange.contains($0) ? $0 - SoundBed.referenceSpeechDb : nil } ?? 0
        var sounds: [(start: Int, samples: [Float], gain: Float, shape: ItemShape?, length: Double)] = []
        for effect in input.audio where effect.kind == .sound {
            let generated = effect.sound?.builtIn
            let url = input.soundURLs[effect.id]
            guard generated != nil || url != nil else { throw VoxClipError.sharedResourcesMissing }
            let start = Int((mapTime(effect.start) * rate).rounded())
            guard start < outputFrames else { continue }
            let length = effect.end - effect.start
            let offset = effect.mediaOffsetSeconds ?? 0
            let sourceLength = effect.sound?.durationSeconds ?? ClipEffect.maximumSoundSeconds
            let edited = effect.mediaOffsetSeconds != nil || effect.fadeInSeconds != nil || effect.fadeOutSeconds != nil ||
                effect.gainPoints != nil || abs(length - sourceLength) >= 1e-6
            let decoded: [Float]
            if let generated { decoded = made[generated] ?? [] }
            else if let url { decoded = try await MusicBedRenderer.decodeStereo(url, upToSeconds: edited ? offset + length : sourceLength) }
            else { continue }
            let first = min(decoded.count, 2 * Int((offset * rate).rounded()))
            let last = min(decoded.count, first + 2 * Int((length * rate).rounded()))
            let samples = edited ? Array(decoded[first..<last]) : decoded
            let shape = edited ? ItemShape(fadeInSeconds: effect.fadeInSeconds, fadeOutSeconds: effect.fadeOutSeconds,
                                           gainPoints: effect.gainPoints) : nil
            sounds.append((start, samples, Float(pow(10, ((effect.gainDb ?? 0) + (generated == nil ? 0 : follow)) / 20)), shape, length))
        }
        guard !tones.isEmpty || !sounds.isEmpty else { return nil }
        sounds.sort { $0.start < $1.start }
        let spans = MusicMix.crossfadeSpans(sounds.map { .init(sourceStart: 0, outputStart: $0.start, count: $0.samples.count / 2) }, rate: rate,
                                            keepingWhole: true)
        try Task.checkCancellation()
        let directory = scratchRoot.appendingPathComponent("voxclip-effects-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("effects.caf")
        let lease = EffectAudioLease(url: url, frames: outputFrames)
        let file = try MusicCAFWriter(url: url, channels: 2)
        let ramp = ClipEffect.bleepRampSeconds
        let block = Int(rate)
        var start = 0
        while start < outputFrames {
            try Task.checkCancellation()
            let count = min(block, outputFrames - start)
            var samples = [Float](repeating: 0, count: count * 2)
            let blockStart = Double(start) / rate, blockEnd = Double(start + count) / rate
            for tone in tones where tone.lowerBound - ramp < blockEnd && tone.upperBound + ramp > blockStart {
                let first = max(start, Int(((tone.lowerBound - ramp) * rate).rounded(.down)))
                let last = min(start + count, Int(((tone.upperBound + ramp) * rate).rounded(.up)) + 1)
                guard first < last else { continue }
                for frame in first..<last {
                    let seconds = Double(frame) / rate
                    let level = 1 - voiceGain(at: seconds, ranges: [tone])
                    let value = Float(ClipEffect.bleepToneAmplitude * level * sin(2 * .pi * ClipEffect.bleepToneHz * seconds))
                    samples[2 * (frame - start)] += value
                    samples[2 * (frame - start) + 1] += value
                }
            }
            for (sound, span) in zip(sounds, spans) where sound.start < start + count && sound.start + span.count > start {
                let from = max(start, sound.start), to = min(start + count, sound.start + span.count)
                for frame in from..<to {
                    let index = 2 * (frame - sound.start)
                    let gain = sound.shape.map {
                        sound.gain * Float(MusicMix.itemGain(at: Double(frame - sound.start) / rate, shape: $0, length: sound.length))
                    } ?? sound.gain
                    let weight = Float(MusicMix.pieceWeight(span, at: frame - sound.start))
                    samples[2 * (frame - start)] += sound.samples[index] * gain * weight
                    samples[2 * (frame - start) + 1] += sound.samples[index + 1] * gain * weight
                }
            }
            try file.append(samples)
            start += count
        }
        file.close()
        return lease
    }
}
