@preconcurrency import AVFoundation
import Foundation
import VoxClipCore

enum RecordingVoice {
    static func stage(_ spans: [CompositionVideoSpan], sources: [String: CompositionRecording], primaryKey: String,
                      joins: [StoryJoins.Audio], gains: [String: Double], rate: Double, scratchRoot: URL,
                      isolation: isolated (any Actor)? = #isolation) async throws -> ClipVoiceLease {
        let grid: CMTimeScale = 48_000
        func samples(_ time: CMTime) -> Int64 { CMTimeConvertScale(time, timescale: grid, method: .roundHalfAwayFromZero).value }
        guard let end = spans.last?.output.end, end.isNumeric, samples(end) > 0 else { throw VoxClipError.everythingCut }
        let frames = samples(end)
        let bytes = try DiskCapacity.checkedMultiply(frames, 8, at: scratchRoot)
        try DiskCapacity.check([.init(directory: scratchRoot, bytes: bytes)])
        let directory = scratchRoot.appendingPathComponent("voxclip-recording-voice-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("voice.caf")
        let lease = ClipVoiceLease(url: url, frames: Int(frames))
        let writer = try MusicCAFWriter(url: url, channels: 2)
        defer { writer.close() }
        let joinsBySeam = Dictionary(uniqueKeysWithValues: joins.map { ($0.seam, $0) })
        for (index, span) in spans.enumerated() {
            try Task.checkCancellation()
            let count = samples(span.output.end) - samples(span.output.start)
            let key = span.recordingKey ?? primaryKey
            guard let recording = sources[key] else { throw VoxClipError.exportFailed("Invalid recording span") }
            var overlays: [(join: StoryJoins.Audio, start: Int64, samples: [Float], gain: Float)] = []
            for (seam, following) in [(span.output.start.value, false), (span.output.end.value, true)] {
                guard let join = joinsBySeam[seam], following == (join.offset < 0),
                      spans.indices.contains(index + (following ? 1 : -1)) else { continue }
                let handleSpan = spans[index + (following ? 1 : -1)]
                let handleKey = handleSpan.recordingKey ?? primaryKey
                guard let handleRecording = sources[handleKey] else { throw VoxClipError.exportFailed("Invalid audio handle") }
                let source = CMTime(value: join.handle.startSample - handleSpan.recordingOffset, timescale: Int32(rate))
                let start = samples(CMTime(value: join.start, timescale: Int32(rate)))
                let length = samples(CMTime(value: join.end, timescale: Int32(rate))) - start
                let range = CMTimeRange(start: source, duration: CMTime(value: length, timescale: grid))
                var handle: [Float] = []
                try await read(handleRecording, range: range, count: length, grid: grid) { pcm, _ in handle += pcm }
                let gain = Float(SocialLoudness.linearGain((gains[handleKey] ?? 0) - (gains[key] ?? 0)))
                overlays.append((join, start - samples(span.output.start), handle, gain))
            }
            try await read(recording, range: span.localSource, count: count, grid: grid) { pcm, start in
                var mixed = pcm
                for overlay in overlays {
                    let from = max(start, overlay.start)
                    let to = min(start + Int64(pcm.count / 2), overlay.start + Int64(overlay.samples.count / 2))
                    guard from < to else { continue }
                    for frame in from..<to {
                        let relative = frame - overlay.start
                        let sample = overlay.join.start + Int64(Double(relative) * rate / Double(grid))
                        let weights = overlay.join.gains(at: sample, rate: rate)
                        for channel in 0..<2 {
                            let destination = Int(frame - start) * 2 + channel
                            mixed[destination] = pcm[destination] * weights.base + overlay.samples[Int(relative) * 2 + channel] * overlay.gain * weights.handle
                        }
                    }
                }
                try writer.append(mixed)
            }
        }
        return lease
    }

    private static func read(_ recording: CompositionRecording, range: CMTimeRange, count: Int64, grid: CMTimeScale,
                             isolation: isolated (any Actor)? = #isolation, write: ([Float], Int64) throws -> Void) async throws {
        var position: Int64 = 0
        func pad(to end: Int64) throws {
            try ExportLoudnessPass.pad(from: position, to: end) { pcm in
                try write(Array(pcm), position)
                position += Int64(pcm.count / 2)
            }
        }
        if let track = recording.audio {
            let reader = try AVAssetReader(asset: recording.asset)
            reader.timeRange = range
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: MediaSupport.pcm(rate: Double(grid), channels: 2))
            output.alwaysCopiesSampleData = false
            let provider = reader.outputProvider(for: output)
            guard reader.startReading() else { throw reader.error ?? VoxClipError.decodeFailed("Cannot decode recording audio") }
            defer { if reader.status == .reading { reader.cancelReading() } }
            while position < count, let buffer = try await MediaReadQueue.next(provider) {
                try Task.checkCancellation()
                let pcm = try MusicBedRenderer.floats(buffer)
                let bufferStart = CMTimeConvertScale(buffer.presentationTimeStamp - range.start, timescale: grid, method: .roundHalfAwayFromZero).value
                let bufferEnd = bufferStart + Int64(pcm.count / 2)
                if bufferEnd <= position { continue }
                let from = max(position, min(count, bufferStart))
                try pad(to: from)
                let to = min(count, bufferEnd)
                if from < to {
                    let slice = Int(from - bufferStart) * 2..<Int(to - bufferStart) * 2
                    try write(Array(pcm[slice]), from)
                }
                position = max(from, to)
            }
            if reader.status == .failed { throw reader.error ?? VoxClipError.decodeFailed("Recording audio did not finish decoding") }
        }
        try pad(to: count)
    }
}
