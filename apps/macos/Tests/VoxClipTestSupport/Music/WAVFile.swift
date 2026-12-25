import Foundation
import VoxClipCore

/// WAV bytes written by hand, so the same samples are the same bytes (no dates, no encoder name). Nothing is clamped in
/// silence: a sample that is not finite throws, and so does one beyond ±1 for an integer encoding (keep such a mix as
/// `.float32`, or lower it first).
package enum WAVFile {
    package enum Encoding: Sendable {
        /// WAVE_FORMAT_IEEE_FLOAT, with the `fact` chunk.
        case float32
        /// 24-bit PCM: jsRound(x × 8 388 607).
        case pcm24
        /// 16-bit PCM: jsRound(x × 32 767).
        case pcm16
    }

    package enum Problem: Error, Sendable, Equatable, LocalizedError {
        case shape(String)
        case notFinite(index: Int)
        /// The largest |sample|, in dBFS, beyond what an integer encoding holds.
        case overFullScale(peakDb: Double)

        package var errorDescription: String? {
            switch self {
            case .shape(let what): "The audio cannot be written as WAV: \(what)."
            case .notFinite(let index): "Sample \(index) is not a number."
            case .overFullScale(let peak): String(format: "The audio peaks at %+.2f dBFS, over full scale; write it as float or lower it.", peak)
            }
        }
    }

    package static func data(interleaved samples: [Float], channels: Int = 2, rate: Int = 48_000, encoding: Encoding = .pcm24) throws -> Data {
        guard (1...8).contains(channels) else { throw Problem.shape("\(channels) channels") }
        guard (8_000...192_000).contains(rate) else { throw Problem.shape("\(rate) Hz") }
        guard samples.count % channels == 0 else { throw Problem.shape("\(samples.count) samples is not a whole number of \(channels)-channel frames") }
        let bytesPerSample = encoding == .float32 ? 4 : encoding == .pcm24 ? 3 : 2
        let frames = samples.count / channels
        let dataBytes = frames * channels * bytesPerSample
        guard dataBytes <= Int(UInt32.max) - 128 else { throw Problem.shape("more than 4 GB of audio") }
        var peak: Float = 0
        for (index, sample) in samples.enumerated() {
            guard sample.isFinite else { throw Problem.notFinite(index: index) }
            peak = max(peak, abs(sample))
        }
        if encoding != .float32, peak > 1 { throw Problem.overFullScale(peakDb: 20 * log10(Double(peak))) }
        let pad = dataBytes % 2
        var out = Data()
        out.reserveCapacity(dataBytes + 64)
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) } }
        let float = encoding == .float32
        let formatBytes = float ? 18 : 16
        let factBytes = float ? 12 : 0
        out.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(4 + 8 + formatBytes + factBytes + 8 + dataBytes + pad))
        out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("fmt ".utf8)); u32(UInt32(formatBytes))
        u16(float ? 3 : 1); u16(UInt16(channels)); u32(UInt32(rate)); u32(UInt32(rate * channels * bytesPerSample))
        u16(UInt16(channels * bytesPerSample)); u16(UInt16(8 * bytesPerSample))
        if float {
            u16(0)
            out.append(contentsOf: Array("fact".utf8)); u32(4); u32(UInt32(frames))
        }
        out.append(contentsOf: Array("data".utf8)); u32(UInt32(dataBytes))
        for sample in samples {
            let value = Double(sample)
            switch encoding {
            case .float32:
                u32(sample.bitPattern)
            case .pcm24:
                let bits = UInt32(bitPattern: Int32(EditingPrimitives.jsRound(value * 8_388_607)))
                out.append(UInt8(bits & 0xFF)); out.append(UInt8((bits >> 8) & 0xFF)); out.append(UInt8((bits >> 16) & 0xFF))
            case .pcm16:
                u16(UInt16(bitPattern: Int16(EditingPrimitives.jsRound(value * 32_767))))
            }
        }
        if pad == 1 { out.append(0) }
        return out
    }

    package static func write(_ samples: [Float], to url: URL, channels: Int = 2, rate: Int = 48_000, encoding: Encoding = .pcm24) throws {
        try Task.checkCancellation()
        let bytes = try data(interleaved: samples, channels: channels, rate: rate, encoding: encoding)
        try Task.checkCancellation()
        try bytes.write(to: url, options: .atomic)
    }
}
