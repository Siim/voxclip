import Foundation
import Testing
@testable import VoxClipMedia

/// Levelling a recording for Whisper works in the buffer it was given (memory Finding 2): a 60-minute take at 16 kHz is
/// 230 MB of samples, and the old copy doubled it while the speech model was loaded. The levels are the same as before.
struct SpeechNativeAudioTests {
    /// The levelling as it was, with its copy, to compare against.
    private static func referenceNormalized(_ samples: [Float]) -> [Float] {
        var power = 0.0, activeCount = 0
        for start in stride(from: 0, to: samples.count, by: 160) {
            let frame = samples[start..<min(start + 160, samples.count)]
            let sum = frame.reduce(0.0) { $0 + Double($1) * Double($1) }
            if sum / Double(frame.count) > 0.000001 { power += sum; activeCount += frame.count }
        }
        let db = activeCount == 0 ? 0 : min(30, max(-20, -20 - 10 * log10(power / Double(activeCount))))
        let gain = Float(pow(10, db / 20))
        return samples.map { min(1, max(-1, $0 * gain)) }
    }

    /// Speech-like bursts with silence between them, some loud enough to clip once raised.
    private static func signal(count: Int, loudness: Float) -> [Float] {
        (0..<count).map { index in
            let burst = (index / 8_000) % 3 == 2 ? Float(0) : loudness
            return burst * sin(Float(index) * 0.07) * (index % 997 == 0 ? 6 : 1)
        }
    }

    @Test(arguments: [Float(0.01), 0.3, 0.9, 0]) func levellingWorksInPlaceWithTheSameLevels(_ loudness: Float) throws {
        let input = Self.signal(count: 16_000 * 3 + 123, loudness: loudness)
        let expected = Self.referenceNormalized(input)
        var address: UnsafePointer<Float>?
        // As the transcriber calls it: on a new array, as `samples(_:)` returns one, which nothing else holds.
        func decoded() -> [Float] {
            let samples = input.map { $0 }
            address = samples.withUnsafeBufferPointer { $0.baseAddress }
            return samples
        }
        let levelled = try SpeechNativeAudio.normalized(decoded())
        #expect(levelled.withUnsafeBufferPointer { $0.baseAddress } == address, "levelled in the buffer it was given")
        #expect(levelled == expected)
        #if DEBUG
        // The old shape, a borrowed array copied into a local and changed, is caught by the same check.
        func borrowedAndCopied(_ samples: [Float]) -> [Float] { var result = samples; result[0] = 0; return result }
        let copied = borrowedAndCopied(decoded())
        #expect(copied.withUnsafeBufferPointer { $0.baseAddress } != address, "the check tells a copy from levelling in place")
        #endif
    }

    @Test func levellingACopyLeavesTheOriginalAlone() throws {
        let input = Self.signal(count: 16_000, loudness: 0.05)
        let levelled = try SpeechNativeAudio.normalized(input)
        #expect(levelled == Self.referenceNormalized(input))
        #expect(input == Self.signal(count: 16_000, loudness: 0.05), "a caller that keeps its array keeps it unchanged")
    }
}
