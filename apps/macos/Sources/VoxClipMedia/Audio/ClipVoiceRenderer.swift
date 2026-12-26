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
    /// What a stretched part reads before its start and past its end, 250 ms, cut away again. The spectral stretch ends its
    /// input in one of two ways from run to run and wears the last 40 to 85 ms down, and its start is not even either, so
    /// neither may lie in the part. Past the end it reads the voice backwards: as loud as the ending, and the next word can't
    /// be heard early.
    static let stretchTail = 12_000
    /// Where the speed changes, the voice at 1× is the bridge: it comes in over the last 5 ms before the change and gives way
    /// to the next part's stretch over the first 10 ms after it. A stretch can move a sharp sound by some 10 ms; this way a
    /// word that begins at the change keeps its start and its place. A part shorter than that is mostly the voice at 1×.
    static let bridge = (before: 240, after: 480)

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
        var flatFrames = 0
        var ending: [Float] = []
        try await read(copy, tracks: [track], mix: audioMix, range: CMTimeRange(start: .zero, duration: editedDuration), pitch: nil) {
            try flatWriter.append($0)
            flatFrames += $0.count / 2
            ending = Array((ending + $0).suffix(stretchTail * 2))
        }
        try flatWriter.append(backwards(ending))
        flatWriter.close()
        // 2. The stretch, pitch kept; 3. level, fades and mute, padded or trimmed to the rendered length.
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
        let parts = parts(timing, frames: flatFrames)
        var carry: [Float] = []
        for (index, part) in parts.enumerated() {
            let held = index + 1 < parts.count ? min(bridge.before, part.length / 2, parts[index + 1].start) : 0
            let before = carry
            carry = []
            var position = -before.count / 2
            var after: [Float] = []
            if part.rate != 1, index > 0 {
                try samples(of: flat, from: part.start, to: part.start + min(bridge.after, part.length)) { after += $0 }
            }
            func take(_ samples: [Float]) throws {
                let count = samples.count / 2, fade = before.count / 2
                var block = samples
                for frame in 0..<count where position + frame < after.count / 2 {
                    let at = position + frame
                    let (old, index, length) = at < 0 ? (before, at + fade, fade) : (after, at, bridge.after)
                    let gain = (Float(index) + 0.5) / Float(length)
                    for side in 0..<2 { block[2 * frame + side] = block[2 * frame + side] * gain + old[2 * index + side] * (1 - gain) }
                }
                let hold = max(0, min(count, part.length - held - position)), to = max(hold, min(count, part.length - position))
                try write(Array(block[0..<(hold * 2)]))
                if to > hold { carry += block[(hold * 2)..<(to * 2)] }
                position += count
            }
            if !before.isEmpty { try samples(of: flat, from: part.start - before.count / 2, to: part.start, handle: take) }
            try await read(part, of: flat, ending: part.end == flatFrames, in: directory, handle: take)
            if position < part.length { try take([Float](repeating: 0, count: (part.length - position) * 2)) }
        }
        while written < frames { try write([Float](repeating: 0, count: min(48_000, frames - written) * 2)) }
        writer.close()
        try? FileManager.default.removeItem(at: flat)
        return lease
    }

    /// A stretch of the voice with one speed, in frames of the edited voice, and the frames it renders to.
    private struct Part {
        let start: Int
        var end: Int
        var length: Int
        let rate: Double
    }

    /// The clip's parts by speed; neighbours with the same speed are one part.
    private static func parts(_ timing: ClipSpeedTiming, frames: Int) -> [Part] {
        var parts: [Part] = []
        for span in timing.segments(through: Double(frames) / rate) {
            let start = Int((span.start * rate).rounded()), end = Int((span.end * rate).rounded())
            let length = Int((timing.rendered(span.end) * rate).rounded()) - Int((timing.rendered(span.start) * rate).rounded())
            if let last = parts.last, last.rate == span.rate {
                parts[parts.count - 1].end = end
                parts[parts.count - 1].length += length
            } else if end > start, length > 0 {
                parts.append(Part(start: start, end: end, length: length, rate: span.rate))
            }
        }
        return parts
    }

    /// Reads one part of the staged voice at its speed. `ending`: the part ends with the voice, which has its tail in the
    /// file already; another part is staged with a tail of its own, because a stretch must read one unbroken piece.
    private static func read(_ part: Part, of flat: URL, ending: Bool, in directory: URL, isolation: isolated (any Actor)? = #isolation,
                             handle: ([Float]) throws -> Void) async throws {
        let lead = part.rate == 1 ? 0 : min(part.start, stretchTail)
        var url = flat, first = part.start - lead
        if part.rate != 1, !ending {
            url = directory.appendingPathComponent("voice-part.caf")
            let writer = try MusicCAFWriter(url: url, channels: 2)
            var last: [Float] = []
            try samples(of: flat, from: first, to: part.end) {
                try writer.append($0)
                last = Array((last + $0).suffix(stretchTail * 2))
            }
            try writer.append(backwards(last))
            writer.close()
            first = 0
        }
        defer { if url != flat { try? FileManager.default.removeItem(at: url) } }
        let asset = AVURLAsset(url: url)
        guard let source = try await MediaSupport.audioTrack(in: asset) else { throw VoxClipError.decodeFailed("Staged voice has no audio") }
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VoxClipError.decodeFailed("Cannot stage the clip speed")
        }
        let frames = lead + part.end - part.start + (part.rate == 1 ? 0 : stretchTail)
        try track.insertTimeRange(CMTimeRange(start: time(first), duration: time(frames)), of: source, at: .zero)
        var skipped = Int((Double(lead) / part.rate).rounded())
        if part.rate != 1 {
            track.scaleTimeRange(CMTimeRange(start: .zero, duration: time(frames)),
                                 toDuration: time(skipped + part.length + Int((Double(stretchTail) / part.rate).rounded())))
        }
        try await read(composition, tracks: [track], mix: nil, range: CMTimeRange(start: .zero, duration: track.timeRange.duration),
                       pitch: part.rate == 1 ? nil : .spectral) {
            let dropped = min(skipped, $0.count / 2)
            skipped -= dropped
            try handle(dropped == 0 ? $0 : Array($0.dropFirst(dropped * 2)))
        }
        withExtendedLifetime(asset) {}
    }

    /// Hands over the staged voice between two frames, a second at a time.
    private static func samples(of flat: URL, from start: Int, to end: Int, handle: ([Float]) throws -> Void) throws {
        let file = try AVAudioFile(forReading: flat, commonFormat: .pcmFormatFloat32, interleaved: true)
        file.framePosition = AVAudioFramePosition(start)
        var left = end - start
        while left > 0 {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(min(left, 48_000))) else {
                throw VoxClipError.decodeFailed("Cannot stage the clip speed")
            }
            try file.read(into: buffer, frameCount: buffer.frameCapacity)
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else { throw VoxClipError.decodeFailed("Cannot stage the clip speed") }
            try handle(Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength) * 2)))
            left -= Int(buffer.frameLength)
        }
    }

    /// 250 ms that go on from `samples` as its mirror image, then silence when it is shorter.
    private static func backwards(_ samples: [Float]) -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(stretchTail * 2)
        for frame in stride(from: samples.count / 2 - 1, through: 0, by: -1) { result += samples[(2 * frame)..<(2 * frame + 2)] }
        return result + [Float](repeating: 0, count: stretchTail * 2 - result.count)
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
