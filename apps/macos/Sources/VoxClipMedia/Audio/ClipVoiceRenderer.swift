@preconcurrency import AVFoundation
import Foundation
import VoxClipCore

/// Keeps the staged clip voice on disk while a preview or export reads it, and removes it afterwards.
public final class ClipVoiceLease: Sendable {
    public let url: URL
    public let frames: Int
    init(url: URL, frames: Int) { self.url = url; self.frames = frames }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

/// Stages a clip's voice with its controls (design.md §6.9), the one path preview and export share:
/// 1. the edited voice at 1× is read through the graph's own mix (the join fades, or the Voice Lab mix as staged);
/// 2. each part with a speed other than 1 is stretched on its own, in a scaled composition read with
///    `AVAudioTimePitchAlgorithm.spectral`, so the voice keeps its pitch, and the parts are joined with a short crossfade;
/// 3. volume, the fades and mute are applied in rendered time (`ClipAudioMix`).
/// The result is a 48 kHz stereo float CAF the composition inserts in place of the voice track, so a music bed measures the
/// voice exactly as it plays.
enum ClipVoiceRenderer {
    static let rate = 48_000.0
    /// What a stretched part reads past its end, 250 ms: the voice that follows, or silence after the clip. The spectral
    /// stretch ends its input in one of two ways from run to run and wears the last 40 to 85 ms down, so it must not end
    /// where the part does. In a composition with several speeds that also moved everything after the part. It reads as much
    /// of the voice before the part, because the stretch's start is not even either.
    static let stretchTail = 12_000
    /// The crossfade where the speed changes, 10 ms from the change on.
    static let joinFade = 480

    static func stage(composition: AVComposition, voice: AVCompositionTrack, audioMix: AVAudioMix?, editedDuration: CMTime,
                      renderedDuration: CMTime, controls: ProjectClipControls, timing: ClipSpeedTiming, scratchRoot: URL,
                      isolation: isolated (any Actor)? = #isolation) async throws -> ClipVoiceLease {
        try Task.checkCancellation()
        let directory = scratchRoot.appendingPathComponent("voxclip-clip-voice-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("voice.caf")
        let frames = Int((renderedDuration.seconds * rate).rounded())
        let lease = ClipVoiceLease(url: url, frames: frames)
        guard frames > 0 else { throw VoxClipError.everythingCut }
        // 1. The edited voice at 1×, as the graph mixes it.
        let flat = directory.appendingPathComponent("voice-1x.caf")
        guard let copy = composition.copy() as? AVComposition, let track = copy.track(withTrackID: voice.trackID) else {
            throw VoxClipError.decodeFailed("Cannot copy the clip voice")
        }
        let flatWriter = try MusicCAFWriter(url: flat, channels: 2)
        try await read(copy, tracks: [track], mix: audioMix, range: CMTimeRange(start: .zero, duration: editedDuration),
                       pitch: nil) { try flatWriter.append($0) }
        try flatWriter.append([Float](repeating: 0, count: stretchTail * 2))
        flatWriter.close()
        // 2. The stretch, pitch kept; 3. level, fades and mute, padded or trimmed to the rendered length.
        let staged = AVURLAsset(url: flat)
        guard let flatTrack = try await MediaSupport.audioTrack(in: staged) else { throw VoxClipError.decodeFailed("Staged voice has no audio") }
        let flatFrames = Int((try await flatTrack.load(.timeRange).duration.seconds * rate).rounded()) - stretchTail
        let writer = try MusicCAFWriter(url: url, channels: 2)
        let duration = Double(frames) / rate
        var written = 0
        func write(_ samples: [Float]) throws {
            let count = min(samples.count / 2, frames - written)
            guard count > 0 else { return }
            var block = Array(samples[0..<(count * 2)])
            for frame in 0..<count {
                let seconds = Double(written + frame) / rate
                let gain = Float(ClipAudioMix.gain(at: seconds, duration: duration, controls: controls))
                block[2 * frame] *= gain
                block[2 * frame + 1] *= gain
            }
            try writer.append(block)
            written += count
        }
        var carry: [Float] = []
        for span in timing.segments(through: Double(flatFrames) / rate) {
            let start = Int((span.start * rate).rounded()), end = min(Int((span.end * rate).rounded()), flatFrames)
            let length = Int((timing.rendered(span.end) * rate).rounded()) - Int((timing.rendered(span.start) * rate).rounded())
            guard end > start, length > 0 else { continue }
            let part = AVMutableComposition()
            guard let track = part.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw VoxClipError.decodeFailed("Cannot stage the clip speed")
            }
            let lead = span.rate == 1 ? 0 : min(start, stretchTail)
            let source = CMTimeRange(start: time(start - lead), duration: time(lead + end - start + stretchTail))
            let skipped = Int((Double(lead) / span.rate).rounded())
            try withExtendedLifetime(staged) { try track.insertTimeRange(source, of: flatTrack, at: .zero) }
            if span.rate != 1 {
                track.scaleTimeRange(CMTimeRange(start: .zero, duration: source.duration),
                                     toDuration: time(skipped + length + Int((Double(stretchTail) / span.rate).rounded())))
            }
            // The first frames fade over from what the part before has past its end; the frames past this end are kept.
            let before = carry
            carry = []
            var position = -skipped
            try await read(part, tracks: [track], mix: nil, range: CMTimeRange(start: .zero, duration: track.timeRange.duration),
                           pitch: span.rate == 1 ? nil : .spectral) { samples in
                var block = Array(samples.dropFirst(max(0, -position) * 2))
                position += (samples.count - block.count) / 2
                for frame in 0..<(block.count / 2) where position + frame < before.count / 2 {
                    let gain = (Float(position + frame) + 0.5) / Float(before.count / 2)
                    for side in 0..<2 {
                        block[2 * frame + side] = block[2 * frame + side] * gain + before[2 * (position + frame) + side] * (1 - gain)
                    }
                }
                let inside = max(0, min(block.count / 2, length - position))
                try write(Array(block[0..<(inside * 2)]))
                let kept = min(block.count / 2, max(inside, length + joinFade - position))
                if kept > inside { carry += block[(inside * 2)..<(kept * 2)] }
                position += block.count / 2
            }
        }
        while written < frames { try write([Float](repeating: 0, count: min(48_000, frames - written) * 2)) }
        writer.close()
        try? FileManager.default.removeItem(at: flat)
        return lease
    }

    private static func time(_ frames: Int) -> CMTime { CMTime(value: CMTimeValue(frames), timescale: 48_000) }

    static func scale(_ duration: CMTime, timing: ClipSpeedTiming, apply: (CMTimeRange, CMTime) -> Void) {
        guard !timing.isIdentity else { return }
        for span in timing.segments(through: duration.seconds).reversed() where span.rate != 1 {
            let start = CMTime(seconds: span.start, preferredTimescale: duration.timescale)
            let end = CMTime(seconds: span.end, preferredTimescale: duration.timescale)
            let outputStart = CMTime(seconds: timing.rendered(span.start), preferredTimescale: duration.timescale)
            let outputEnd = CMTime(seconds: timing.rendered(span.end), preferredTimescale: duration.timescale)
            if end > start && outputEnd > outputStart { apply(CMTimeRange(start: start, end: end), outputEnd - outputStart) }
        }
    }

    /// Streams interleaved stereo floats at 48 kHz from `tracks` through `mix`, stretching with `pitch` when given.
    private static func read(_ asset: AVAsset, tracks: [AVAssetTrack], mix: AVAudioMix?, range: CMTimeRange,
                             pitch: AVAudioTimePitchAlgorithm?, isolation: isolated (any Actor)? = #isolation,
                             handle: ([Float]) throws -> Void) async throws {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: MediaSupport.pcm(rate: rate, channels: 2))
        output.audioMix = mix
        if let pitch { output.audioTimePitchAlgorithm = pitch }
        output.alwaysCopiesSampleData = false
        let provider = reader.outputProvider(for: output)
        guard reader.startReading() else { throw reader.error ?? VoxClipError.decodeFailed("Cannot read the clip voice") }
        while let ready = try await MediaReadQueue.next(provider) {
            try Task.checkCancellation()
            try handle(try MusicBedRenderer.floats(ready))
        }
        guard reader.status == .completed else {
            throw VoxClipError.decodeFailed(reader.error?.localizedDescription ?? "The clip voice did not finish reading")
        }
    }
}
