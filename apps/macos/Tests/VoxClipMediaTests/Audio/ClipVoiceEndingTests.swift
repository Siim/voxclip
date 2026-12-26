import AVFoundation
import Foundation
import Testing
import VoxClipCore
@testable import VoxClipMedia

/// A voice whose speed was changed, in the whole clip or in parts. AVFoundation's spectral stretch ends the same input in
/// one of two ways from run to run and wears its last 40 to 85 ms down: that took the end of the last word, and after a
/// faster part inside the clip everything that followed differed too, in preview and export.
@Suite(.serialized) struct ClipVoiceEndingTests {
    static let rate = 48_000
    static let timings: [(name: String, timing: ClipSpeedTiming)] = [
        ("faster", ClipSpeedTiming(speed: 1.25)),
        ("slower", ClipSpeedTiming(speed: 0.5)),
        ("only the end is faster", ClipSpeedTiming(speed: 1, overrides: [.init(start: 0.8, end: 1.6, rate: 1.25)])),
        ("only the end is not faster", ClipSpeedTiming(speed: 1.25, overrides: [.init(start: 0.8, end: 1.6, rate: 1)])),
        ("three speeds", ClipSpeedTiming(speed: 1, overrides: [.init(start: 0.3, end: 0.8, rate: 1.5), .init(start: 0.8, end: 1.2, rate: 0.75)])),
    ]

    /// `voice`, one channel at 48 kHz, as preview and export play it with `timing`.
    private func staged(_ voice: [Float], _ timing: ClipSpeedTiming, in folder: URL) async throws -> [Float] {
        let url = folder.appendingPathComponent("voice-\(UUID().uuidString).caf")
        let writer = try MusicCAFWriter(url: url, channels: 2)
        try writer.append(voice.flatMap { [$0, $0] })
        writer.close()
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let composition = AVMutableComposition()
        let edited = CMTime(value: CMTimeValue(voice.count), timescale: CMTimeScale(Self.rate))
        let copy = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try copy.insertTimeRange(CMTimeRange(start: .zero, duration: edited), of: track, at: .zero)
        let rendered = CMTime(value: CMTimeValue((timing.rendered(edited.seconds) * Double(Self.rate)).rounded()), timescale: CMTimeScale(Self.rate))
        let lease = try await ClipVoiceRenderer.stage(composition: composition, voice: copy, audioMix: nil, editedDuration: edited,
                                                      renderedDuration: rendered, controls: ProjectClipControls(clipId: "c"), timing: timing, scratchRoot: folder)
        withExtendedLifetime(asset) {}
        let samples = try Self.samples(lease.url)
        #expect(samples.count == Int(rendered.value))
        return samples
    }

    /// The first channel of a sound at 48 kHz.
    private static func samples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: try #require(buffer.floatChannelData)[0], count: Int(buffer.frameLength)))
    }

    private func level(_ samples: ArraySlice<Float>) -> Double {
        10 * log10(samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count))
    }

    private func inFolder<T>(_ work: (URL) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-voice-ending-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await work(folder)
    }

    /// 1.6 s of a steady tone: the same samples every time, as loud to the last moment and across each change of speed.
    @Test(.timeLimit(.minutes(5)), arguments: 0..<5) func aChangedSpeedSoundsTheSameEveryTime(_ index: Int) async throws {
        let (name, timing) = Self.timings[index]
        let tone = (0..<Self.rate * 8 / 5).map { Float(0.5 * sin(2 * Double.pi * 441 * Double($0) / Double(Self.rate))) }
        var results: [[Float]] = []
        try await inFolder { folder in
            for _ in 0..<12 {
                let result = try await staged(tone, timing, in: folder)
                if !results.contains(result) { results.append(result) }
            }
        }
        #expect(results.count == 1, "\(name): \(results.count) results in 12 runs")
        let result = results[0], window = Self.rate / 50
        let levels = (0..<result.count / window).map { level(result[(result.count - ($0 + 1) * window)..<(result.count - $0 * window)]) - level(tone[...]) }
        // The tone's own steps reach 0.029; more is a click. At half speed the stretch itself has one in the clip's last 25 ms.
        let step = zip(result, result.dropFirst()).dropLast(1_200).map { abs($0 - $1) }.max() ?? 0
        #expect(levels.allSatisfy { (-2.6...0.5).contains($0) }, "\(name): \(levels)")
        #expect(step < 0.035, "\(name): \(step)")
    }

    /// Beeps every 100 ms: each is where the picture is.
    @Test(.timeLimit(.minutes(5)), arguments: 0..<5) func aChangedSpeedKeepsTheVoiceWithThePicture(_ index: Int) async throws {
        let (name, timing) = Self.timings[index]
        let centres = (0..<15).map { 0.05 + 0.1 * Double($0) }
        var beeps = [Float](repeating: 0, count: Self.rate * 8 / 5)
        for centre in centres {
            for frame in -480..<480 {
                let at = Double(frame) / Double(Self.rate)
                beeps[Int((centre * Double(Self.rate)).rounded()) + frame] = Float(0.5 * cos(.pi * at / 0.02) * cos(2 * .pi * 1_000 * at))
            }
        }
        let result = try await inFolder { try await staged(beeps, timing, in: $0) }
        let off = centres.map { centre -> Double in
            let expected = timing.rendered(centre), reach = 0.03
            let range = max(0, Int((expected - reach) * Double(Self.rate)))..<min(result.count, Int((expected + reach) * Double(Self.rate)))
            let power = range.map { Double(result[$0] * result[$0]) }
            return (zip(range, power).reduce(0) { $0 + Double($1.0) * $1.1 } / power.reduce(0, +) / Double(Self.rate) - expected) * 1_000
        }
        #expect(off.allSatisfy { abs($0) < 4 }, "\(name): \(off)")
    }

    /// A short sound right after a change of speed is where the change is, whole, and nothing of it is heard before.
    @Test(.timeLimit(.minutes(5)), arguments: [(0.5, 1), (0.5, 2), (1, 0.5), (1, 0.75), (1, 1.25), (1, 2), (1.5, 0.75), (2, 1)], [0.03, 0.15, 0.8])
    func aWordRightAfterAChangeOfSpeedKeepsItsStart(_ speeds: (before: Double, after: Double), _ change: Double) async throws {
        let beep = 288, at = Int(change * Double(Self.rate))
        let voice = (0..<(at + Self.rate / 5)).map { frame -> Float in
            (0..<beep).contains(frame - at) ? Float(0.5 * sin(.pi * Double(frame - at) / Double(beep)) * sin(2 * .pi * Double(frame - at) / 48)) : 0
        }
        let timing = ClipSpeedTiming(speed: speeds.after, overrides: [.init(start: 0, end: change, rate: speeds.before)])
        let result = try await inFolder { try await staged(voice, timing, in: $0) }
        let from = Int((timing.rendered(change) * Double(Self.rate)).rounded())
        let energy = { (samples: ArraySlice<Float>) in samples.reduce(0) { $0 + Double($1 * $1) } }
        let off = 10 * log10(energy(result[from...]) * speeds.after / energy(voice[...]))
        let peak = result.indices.max { abs(result[$0]) < abs(result[$1]) }! - from
        let early = result[..<from].map(abs).max() ?? 1
        // A stretch doesn't make so short a sound longer or shorter, so its energy need not follow the speed.
        #expect((-5...3).contains(off) && (96..<240).contains(peak) && early < 0.01, "\(off) dB, peak at \(peak), \(early) before the change")
    }

    /// A part of a few samples makes no click. The most is 1 ms of the tone left out within 0.5 ms; a click was 0.6.
    @Test(.timeLimit(.minutes(5)), arguments: [0.5, 0.75, 1.5, 2]) func aVeryShortPartMakesNoClick(_ rate: Double) async throws {
        let tone = (0..<Self.rate).map { Float(0.5 * sin(2 * Double.pi * 441 * Double($0) / Double(Self.rate))) }
        for frames in [1, 2, 3, 10, 48, 240, 480, 600, 1_000] {
            let end = Double(12_000 + frames) / Double(Self.rate)
            let result = try await inFolder { try await staged(tone, ClipSpeedTiming(speed: 1, overrides: [.init(start: 0.25, end: end, rate: rate)]), in: $0) }
            let step = zip(result, result.dropFirst()).map { abs($0 - $1) }.max() ?? 1
            #expect(step < 0.1, "\(frames) frames at \(rate): \(step)")
        }
    }

    /// Two overrides side by side with the same speed are one part.
    @Test(.timeLimit(.minutes(5))) func neighboursWithTheSameSpeedSoundLikeOne() async throws {
        let tone = (0..<Self.rate * 8 / 5).map { Float(0.5 * sin(2 * Double.pi * 441 * Double($0) / Double(Self.rate))) }
        let split = (0..<20).map { ClipSpeedTiming.Span(start: 0.8 + 0.005 * Double($0), end: 0.8 + 0.005 * Double($0 + 1), rate: 1.25) }
        let (one, many) = try await inFolder { folder in
            (try await staged(tone, ClipSpeedTiming(speed: 1, overrides: [.init(start: 0.8, end: 0.9, rate: 1.25)]), in: folder),
             try await staged(tone, ClipSpeedTiming(speed: 1, overrides: split), in: folder))
        }
        #expect(one == many)
    }

    /// Real speech, cut in the middle of a word: the word is there to its end.
    @Test(.timeLimit(.minutes(5)), arguments: [0.75, 1.25, 1.5]) func aChangedSpeedKeepsTheLastWord(_ speed: Double) async throws {
        let shared = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VOXCLIP_SHARED_DIR"]))
        let speech = try Self.samples(shared.appendingPathComponent("fixtures/voice-lab/speaker/1089-134686-0000-48000.wav"))
        let count = Self.rate * 8 / 5, window = Self.rate / 50
        let start = try #require(stride(from: 0, to: speech.count - count, by: window * 5).max {
            level(speech[($0 + count - window * 3)..<($0 + count)]) < level(speech[($1 + count - window * 3)..<($1 + count)])
        })
        let voice = Array(speech[start..<(start + count)])
        let result = try await inFolder { try await staged(voice, ClipSpeedTiming(speed: speed), in: $0) }
        let part = Int(Double(window) * speed)
        let off = (1...4).map { level(result[(result.count - $0 * window)..<(result.count - ($0 - 1) * window)]) - level(voice[(count - $0 * part)..<(count - ($0 - 1) * part)]) }
        #expect(off.allSatisfy { abs($0) < 4 }, "\(speed): \(off)")
    }
}
