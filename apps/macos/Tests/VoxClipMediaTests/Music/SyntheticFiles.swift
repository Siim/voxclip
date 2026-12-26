@preconcurrency import AVFoundation
import Foundation
import VoxClipCore
import VoxClipTestSupport

/// Writes synthetic tracks to files in the formats VoxClip accepts, one second at a time.
enum SyntheticFiles {
    enum Format: String, Sendable, CaseIterable {
        case wav16, wavFloat, aiff, aac, flac

        package var fileExtension: String {
            switch self {
            case .wav16, .wavFloat: "wav"
            case .aiff: "aiff"
            case .aac: "m4a"
            case .flac: "flac"
            }
        }
    }

    static func write(_ track: SyntheticTrack, to url: URL, format: Format) throws {
        let channels = AVAudioChannelCount(track.channels)
        var settings: [String: Any] = [AVSampleRateKey: track.rate, AVNumberOfChannelsKey: Int(channels)]
        switch format {
        case .wav16, .aiff:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = 16
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = format == .aiff
            settings[AVLinearPCMIsNonInterleaved] = false
        case .wavFloat:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = 32
            settings[AVLinearPCMIsFloatKey] = true
            settings[AVLinearPCMIsBigEndianKey] = false
            settings[AVLinearPCMIsNonInterleaved] = false
        case .aac:
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVEncoderBitRateKey] = 128_000 * Int(channels) / 2
        case .flac:
            settings[AVFormatIDKey] = kAudioFormatFLAC
            settings[AVEncoderBitDepthHintKey] = 16
        }
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: track.rate, channels: channels, interleaved: false) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let chunk = Int(track.rate)
        var start = 0
        while start < track.frameCount {
            let samples = track.render(from: start, count: chunk)
            let frames = samples.count / track.channels
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { throw CocoaError(.fileWriteUnknown) }
            buffer.frameLength = AVAudioFrameCount(frames)
            for channel in 0..<track.channels {
                let lane = buffer.floatChannelData![channel]
                for frame in 0..<frames { lane[frame] = samples[frame * track.channels + channel] }
            }
            try file.write(from: buffer)
            start += chunk
        }
        file.close()
    }

    /// Keeps the first `share` of the file's bytes: the header still promises the whole length.
    static func cutOff(_ url: URL, keeping share: Double, to target: URL) throws {
        let data = try Data(contentsOf: url)
        try data.prefix(Int(Double(data.count) * share)).write(to: target)
    }
}
