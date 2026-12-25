import CryptoKit
import Foundation
import VoxClipTestSupport
@testable import VoxClipCore

/// The shared numbers a second implementation (C#) is checked against, written by `music-facts-bench vectors` into
/// runs/vectors and replayed by VectorTests. Small on purpose (under 200 kB): two PCM inputs through Stage A, three compact
/// tracks and two constant runs through Stage B, one hand-made placement grid, one setting per sound and one bed.
/// Float32 arrays are base64 of little-endian IEEE 754 bytes, so they read back bit for bit.
enum MusicFactsVectors {
    static let files = ["stage-a.json", "stage-b.json", "sounds.json"]

    // MARK: Lanes

    struct Lanes: Codable, Sendable, Equatable {
        var sampleFrames: Int
        var peak: Float
        /// Base64 Float32 lanes; or `runs` of constant frames.
        var whole: String?
        var bands: [String]?
        var runs: [Run]?

        struct Run: Codable, Sendable, Equatable {
            var frames: Int
            var whole: Float
            var bands: [Float]
        }

        init(_ features: MusicFeatures) {
            sampleFrames = features.sampleFrames; peak = features.peak
            whole = MusicFactsVectors.base64(features.whole); bands = features.bands.map(MusicFactsVectors.base64)
        }

        init(runs: [Run], peak: Float) {
            self.runs = runs; self.peak = peak
            sampleFrames = runs.reduce(0) { $0 + $1.frames } * 480
        }

        /// The features at 48 kHz, through the checked initializer.
        func features() throws -> MusicFeatures {
            var lanes: [Float] = [], bandLanes: [[Float]] = Array(repeating: [], count: MusicBands.count)
            if let runs {
                for run in runs {
                    lanes += [Float](repeating: run.whole, count: run.frames)
                    for band in 0..<MusicBands.count { bandLanes[band] += [Float](repeating: run.bands[band], count: run.frames) }
                }
            } else {
                lanes = try MusicFactsVectors.floats(whole ?? "")
                bandLanes = try (bands ?? []).map(MusicFactsVectors.floats)
            }
            return try MusicFeatures(validating: 48_000, hopFrames: 480, sampleFrames: sampleFrames, whole: lanes, bands: bandLanes, peak: peak)
        }
    }

    static func base64(_ values: [Float]) -> String {
        var bytes = Data(capacity: 4 * values.count)
        for value in values { withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
        return bytes.base64EncodedString()
    }

    static func floats(_ text: String) throws -> [Float] {
        guard let data = Data(base64Encoded: text), data.count % 4 == 0 else { throw CocoaError(.coderReadCorrupt) }
        return stride(from: 0, to: data.count, by: 4).map { offset in
            let bits = data[(data.startIndex + offset)..<(data.startIndex + offset + 4)].enumerated()
                .reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            return Float(bitPattern: bits)
        }
    }

    static func sha256(_ values: [Float]) -> String {
        let bytes = values.withUnsafeBytes { Data($0) }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    // MARK: Stage A

    struct StageA: Codable, Sendable {
        struct Case: Codable, Sendable {
            var name: String
            var rate: Double
            var channels: Int
            /// The samples go in as two appends, split at this frame (not a multiple of the hop).
            var splitFrame: Int
            var samples: String
            var hop: Int
            /// The 12 band sections (b0, b1, b2, a1, a2), band 0 first.
            var sections: [[Double]]
            var lanes: Lanes
        }
        /// jsRound(x) for literal halves and their neighbours: [x, result].
        var jsRound: [[Double]]
        var cases: [Case]
    }

    /// Mono 44.1 kHz: an impulse, a 1 kHz tone, samples alternating ±0.5, decaying noise; 1 102 samples (a partial last hop).
    static func monoInput() -> [Float] {
        var hash = SyntheticHash(seed: 7)
        return (0..<1_102).map { index -> Float in
            switch index {
            case 0: return 0.9
            case 1..<100: return 0
            case 100..<600: return Float(0.3 * sin(2 * Double.pi * 1_000 * Double(index) / 44_100))
            case 600..<800: return index % 2 == 0 ? 0.5 : -0.5
            default:
                let fall: Double = 1 - Double(index - 800) / 302
                let value: Double = (hash.unit() * 2 - 1) * 0.2 * fall
                return Float(value)
            }
        }
    }

    /// Stereo 48 kHz: a tone with the right channel the left one's opposite (the mono sum is silent), then noise in both,
    /// an impulse on the left only, silence; 1 200 frames (a partial last hop).
    static func stereoInput() -> [Float] {
        var hash = SyntheticHash(seed: 11)
        var samples: [Float] = []
        for frame in 0..<1_200 {
            switch frame {
            case 0..<500:
                let left = Float(0.4 * sin(2 * Double.pi * 440 * Double(frame) / 48_000))
                samples += [left, -left]
            case 500..<900:
                let value = Float((hash.unit() * 2 - 1) * 0.2)
                samples += [value, value]
            case 900: samples += [1, 0]
            default: samples += [0, 0]
            }
        }
        return samples
    }

    static func stageAFeatures(_ samples: [Float], rate: Double, channels: Int, split: Int) throws -> MusicFeatures {
        var accumulator = try MusicFeatureAccumulator(sampleRate: rate, channels: channels)
        try accumulator.append(Array(samples[0..<(split * channels)]))
        try accumulator.append(Array(samples[(split * channels)...]))
        return accumulator.finish()
    }

    static let jsRoundInputs: [Double] = [0.5, 1.5, 2.5, -0.5, -1.5, -2.5, 0.49999999999999994, 0.5000000000000001,
                                                 2.4999999999999996, -0.49999999999999994, -0.5000000000000001, 4_503_599_627_370_495.5, 0, 1e-300]

    static func stageA() throws -> StageA {
        let cases = try [("mono-44100", 44_100.0, 1, 700, monoInput()), ("stereo-48000", 48_000.0, 2, 700, stereoInput())].map { item in
            let features = try stageAFeatures(item.4, rate: item.1, channels: item.2, split: item.3)
            return StageA.Case(name: item.0, rate: item.1, channels: item.2, splitFrame: item.3, samples: base64(item.4),
                               hop: MusicFeatures.hop(rate: item.1) ?? 0,
                               sections: MusicBands.sections(rate: item.1).map { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] },
                               lanes: Lanes(features))
        }
        return StageA(jsRound: jsRoundInputs.map { [$0, EditingPrimitives.jsRound($0)] }, cases: cases)
    }

    // MARK: Stage B

    struct StageB: Codable, Sendable {
        struct Case: Codable, Sendable {
            var name: String
            var sha256: String
            var lanes: Lanes
            var facts: MusicFacts
            /// What Claude reads, for people; the C# text may differ in wording, not in numbers.
            var summary: String
        }
        var cases: [Case]
    }

    static let constantDigest = String(repeating: "cd", count: 32)

    static func powerRun(seconds: Double, db: Double?) -> Lanes.Run {
        let power: Float = db.map { Float(pow(10, $0 / 10)) } ?? 0
        return Lanes.Run(frames: Int((seconds * 100).rounded()), whole: power, bands: [0, 0, power, 0, 0, 0])
    }

    /// The compact tracks: a drop after a hard stop (its bars come from the accents; the drop-set bar 1 is not among the
    /// vectors), a tempo change, a beatless passage; silence and the B1 quiet prefix as constant runs.
    static func stageBInputs() throws -> [(name: String, sha256: String, lanes: Lanes)] {
        var inputs: [(String, String, Lanes)] = []
        let drop = SyntheticTracks.drop(stop: true, seconds: 12, fadeSeconds: 1).starting(at: 4, name: "drop-with-stop-8")
        for track in [drop, SyntheticTracks.tempoChange(slowBeats: 16, seconds: 20),
                      SyntheticTracks.noBeat(seconds: 8)] {
            inputs.append((track.name, track.digest, Lanes(try track.features())))
        }
        inputs.append(("silence-runs", constantDigest, Lanes(runs: [powerRun(seconds: 3, db: nil)], peak: 0)))
        inputs.append(("quiet-prefix-runs", constantDigest, Lanes(runs: [powerRun(seconds: 100, db: -72), powerRun(seconds: 3, db: -69)], peak: 0.0006)))
        return inputs
    }

    static func stageB() throws -> StageB {
        StageB(cases: try stageBInputs().map { input in
            let facts = try MusicFactsAnalyzer.analyze(try input.lanes.features(), sha256: input.sha256)
            return StageB.Case(name: input.name, sha256: input.sha256, lanes: input.lanes, facts: facts, summary: facts.summary)
        })
    }

    // MARK: Sounds

    struct Sounds: Codable, Sendable {
        struct Sound: Codable, Sendable {
            var settings: SoundSettings
            var frames: Int
            /// The first four SplitMix64 values, hexadecimal.
            var noise: [String]
            /// [frame, left, right] at the edges, the attack, inside, the peak and the tail.
            var samples: [[Double]]
            var levels: SoundLevels
            /// SHA-256 of the Float32 samples: the same only on the same build and machine type.
            var sha256: String
        }
        struct Bed: Codable, Sendable {
            var placements: [SoundPlacement]
            var lengthSeconds: Double
            var frames: Int
            var samples: [[Double]]
            var levels: SoundLevels
            var trimmed: [Int]
            var skipped: [Int]
            var overFullScaleDb: Double?
            var sha256: String
        }
        /// The build that wrote the digests: "release" or "debug". The riser's and the whoosh's bytes differ between the
        /// two builds of the same source (the picked samples and the levels do not), so digests compare only within one.
        var build: String
        var sounds: [Sound]
        var bed: Bed
    }

    static var build: String {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }

    /// One setting per sound: short, long, panned and varied values spread over the six.
    static let soundSettings: [SoundSettings] = [
        SoundSettings(.hit, lengthSeconds: 0.3, brightness: 0.9),
        SoundSettings(.riser, lengthSeconds: 12, brightness: 0.2, pitchSemitones: 3),
        SoundSettings(.whoosh, pan: -1, variation: 2),
        SoundSettings(.tick, lengthSeconds: 0.01, pitchSemitones: 7, variation: 5),
        SoundSettings(.pop, pitchSemitones: -12, pan: 0.7, peakDb: -6),
        SoundSettings(.chime, lengthSeconds: 6, brightness: 1, pan: 0.3),
    ]

    /// A bed with overlap, clipping (five hits on one frame) and a riser ending at a time that is not a whole frame.
    static func bedPlacements() throws -> [SoundPlacement] {
        [SoundPlacement(SoundSettings(.tick), at: 0.1), try .ending(SoundSettings(.riser, lengthSeconds: 1), at: 1.234_567)]
            + Array(repeating: SoundPlacement(SoundSettings(.hit), at: 1.234_567), count: 5)
            + [SoundPlacement(SoundSettings(.whoosh), at: 1.9), SoundPlacement(SoundSettings(.chime), at: 40)]
    }

    static func picks(_ samples: [Float]) -> [Int] {
        let frames = samples.count / 2
        guard frames > 0 else { return [] }
        var peak = 0
        for frame in 0..<frames where abs(samples[2 * frame]) + abs(samples[2 * frame + 1]) > abs(samples[2 * peak]) + abs(samples[2 * peak + 1]) { peak = frame }
        return Array(Set([0, 1, min(frames - 1, 2), min(frames - 1, 48), min(frames - 1, 480), frames / 3, peak, max(0, frames - 3), frames - 1])).sorted()
    }

    static func pick(_ samples: [Float]) -> [[Double]] {
        picks(samples).map { [Double($0), Double(samples[2 * $0]), Double(samples[2 * $0 + 1])] }
    }

    static func sounds() throws -> Sounds {
        let sounds = soundSettings.map { settings -> Sounds.Sound in
            let sound = BuiltInSounds.make(settings)
            return Sounds.Sound(settings: sound.settings, frames: sound.frames,
                                noise: BuiltInSounds.noiseSequence(settings, count: 4).map { String($0, radix: 16) },
                                samples: pick(sound.samples), levels: sound.levels, sha256: sha256(sound.samples))
        }
        let placements = try bedPlacements()
        let bed = try SoundBed.render(placements, lengthSeconds: 2)
        return Sounds(build: build, sounds: sounds, bed: Sounds.Bed(placements: placements, lengthSeconds: 2, frames: bed.frames, samples: pick(bed.samples),
                                                      levels: bed.levels, trimmed: bed.trimmed, skipped: bed.skipped,
                                                      overFullScaleDb: bed.overFullScaleDb, sha256: sha256(bed.samples)))
    }

    // MARK: Writing

    static func write(to folder: URL) throws {
        let encoder = encoder()
        let stageB = try stageB()
        let parts: [(String, Data)] = [
            ("stage-a.json", try encoder.encode(try stageA())), ("stage-b.json", try encoder.encode(stageB)),
            ("sounds.json", try encoder.encode(try sounds())),
        ]
        var total = 0
        for (name, data) in parts {
            try data.write(to: folder.appendingPathComponent(name), options: .atomic)
            total += data.count
            print("\(folder.appendingPathComponent(name).path)  \(data.count / 1024) kB")
        }
        print("all together \(total / 1024) kB")
        for item in stageB.cases { print("\n== \(item.name)\n\(item.summary)") }
    }
}
