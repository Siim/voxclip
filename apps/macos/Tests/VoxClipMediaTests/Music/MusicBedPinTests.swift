import AVFoundation
import CryptoKit
import Foundation
import Testing
import VoxClipCore
@testable import VoxClipMedia

/// Fingerprints of the bed the renderer writes, through its plan and mix and through the shared pipeline with a clip speed,
/// a reordered edit and edited segments. The checks hold on any machine; the printed `music-bed-pin` lines are the
/// fingerprint compared before and after a change that should not move a sample (doc/spec/music.md §4.3). They are
/// printed, not pinned, because the last bits of pow and log10 may differ between macOS releases.
@Suite(.serialized, .offlineFixtures) struct MusicBedPinTests {
    static func fingerprint(_ samples: [Float]) -> String {
        let digest = samples.withUnsafeBytes { SHA256.hash(data: Data($0)) }
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func entry(duration: Double, ducking: Bool, fadeIn: Double, fadeOut: Double, offset: Double = 0,
                              gain: Double = -20, segments: [MusicSegment]? = nil, duckDb: Double? = nil) -> ProjectMusic {
        var entry = ProjectMusic(id: "music-a", clipId: nil, asset: MusicAsset(file: "p/music-test.caf", sha256: String(repeating: "a", count: 64),
                                                                              durationSeconds: duration),
                                 source: .file, title: "test", license: .own, gainDb: gain, ducking: ducking, fadeInSeconds: fadeIn,
                                 fadeOutSeconds: fadeOut, startOffsetSeconds: offset)
        entry.segments = segments
        entry.duckDb = duckDb
        return entry
    }

    /// 10 ms speech levels: 0.4 s of talk every second.
    private static func speech(seconds: Double) -> [Double] {
        (0..<Int(seconds * 100)).map { $0 % 100 < 40 ? -20 : -70 }
    }

    private static let segments: [MusicSegment] = [
        .init(id: "a", anchorSeconds: 0.4, lengthSeconds: 2.2, songFromSeconds: 0.9, loop: false, gainDb: 0,
              fadeInSeconds: 0.3, fadeOutSeconds: 0.4, gainPoints: [.init(t: 0.5, db: -9), .init(t: 1.6, db: 0)]),
        .init(id: "b", anchorSeconds: 2.3, lengthSeconds: 2.5, songFromSeconds: 3.7, loop: false, gainDb: -3,
              fadeInSeconds: 0.2, fadeOutSeconds: 0.2, gainPoints: nil),
        .init(id: "c", anchorSeconds: 4.6, lengthSeconds: 3, songFromSeconds: 5.2, loop: true, gainDb: -6,
              fadeInSeconds: 0, fadeOutSeconds: 1, gainPoints: nil),
    ]

    @Test func planMixFingerprints() throws {
        let rate = Double(MusicBedTests.rate)
        let track = MusicBedTests.noise(frames: 6 * MusicBedTests.rate, amplitude: 0.5)
        let short = MusicBedTests.noise(frames: Int(1.5 * rate), amplitude: 0.4, seed: 11)
        let edit = EditPlan(sampleRate: rate, totalSamples: 480_000,
                            kept: [.init(startSample: 240_000, endSample: 336_000), .init(startSample: 48_000, endSample: 216_000)],
                            partSeams: [96_000])
        let timing = ClipSpeedTiming(speed: 1.25, overrides: [.init(start: 1, end: 2, rate: 0.5)])
        let cases: [(String, [Float], ProjectMusic, Int, (Double) -> Double)] = [
            ("trim", track, Self.entry(duration: 6, ducking: true, fadeIn: 0.5, fadeOut: 1.5, offset: 0.7), 240_000, { $0 }),
            ("loop", short, Self.entry(duration: 1.5, ducking: false, fadeIn: 0, fadeOut: 0, offset: 0.5), 384_000, { $0 }),
            ("loop-duck", short, Self.entry(duration: 1.5, ducking: true, fadeIn: 1, fadeOut: 2, offset: 1.4, gain: -12, duckDb: -6), 300_001, { $0 }),
            ("segments", track, Self.entry(duration: 6, ducking: true, fadeIn: 0.5, fadeOut: 0.5, segments: Self.segments), 360_000, { $0 }),
            ("segments-speed", track, Self.entry(duration: 6, ducking: false, fadeIn: 0, fadeOut: 0, segments: Self.segments),
             Int((timing.rendered(edit.duration) * rate).rounded()), { timing.rendered(edit.mapTime($0)) }),
        ]
        for (name, music, entry, frames, mapTime) in cases {
            let plan = try #require(MusicBedPlan(track: music, speech: Self.speech(seconds: Double(frames) / rate + 1), entry: entry,
                                                 outputFrames: frames, rate: rate, mapTime: mapTime), "\(name)")
            let mixed = plan.mix(music, from: 0, count: frames)
            #expect(mixed.count == 2 * frames && mixed.allSatisfy(\.isFinite), "\(name)")
            #expect(plan.mix(music, from: 4_801, count: frames - 4_801) == Array(mixed[(2 * 4_801)...]), "\(name) blocks")
            print("music-bed-pin plan \(name) frames \(frames) gain \(plan.bedGainDb) \(Self.fingerprint(mixed))")
        }
    }

    /// The bed's clock gives the length the pipeline's CMTime of the rendered samples held: the same Double.
    @Test func bedClockSecondsAreThePipelinesCMTimeSeconds() {
        var mismatches = 0
        for rate in [8_000, 22_050, 44_100, 48_000, 96_000] {
            for samples in stride(from: Int64(1), through: 90_000_000, by: 104_729) {
                if CMTime(value: samples, timescale: Int32(rate)).seconds != Double(samples) / Double(Int32(rate)) { mismatches += 1 }
            }
        }
        #expect(mismatches == 0)
        let plan = EditPlan(sampleRate: 44_100, totalSamples: 44_103, kept: [.init(startSample: 0, endSample: 44_103)])
        var request = RenderRequest(sourceURL: URL(fileURLWithPath: "/dev/null"), plan: plan,
                                    output: .init(size: .init(width: 320, height: 180), fps: 30, videoBitrate: 1_000_000))
        request.clipControls = ProjectClipControls(clipId: "c", speed: 1.25)
        let clock = request.musicBedClock
        #expect(clock.renderedSamples == 35_282 && clock.seconds == CMTime(value: request.renderedSamples, timescale: 44_100).seconds)
        #expect(clock.outputFrames == 38_402 && clock.time(0.5) == request.speedTiming.rendered(request.timeline.mapTime(0.5)))
    }

    /// The bed the shared pipeline stages for a sped-up, reordered clip with edited segments, and the edited audio with it.
    @Test(.timeLimit(.minutes(2))) func pipelineBedFingerprint() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-music-pin-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
        let trackURL = directory.appendingPathComponent("bed.caf")
        try MusicBedTests.caf(MusicBedTests.noise(frames: 6 * MusicBedTests.rate, amplitude: 0.5), channels: 2, to: trackURL)
        let plan = EditPlan(sampleRate: 48_000, totalSamples: 96_000,
                            kept: [.init(startSample: 52_800, endSample: 91_200), .init(startSample: 4_800, endSample: 43_200)], partSeams: [38_400])
        var request = RenderRequest(sourceURL: source, plan: plan, output: .init(size: .init(width: 320, height: 180), fps: 30, videoBitrate: 1_000_000))
        request.clipControls = ProjectClipControls(clipId: "c", speed: 1.25)
        let segments: [MusicSegment] = [
            .init(id: "a", anchorSeconds: 1.2, lengthSeconds: 0.7, songFromSeconds: 0.9, loop: false, gainDb: 0,
                  fadeInSeconds: 0.2, fadeOutSeconds: 0.1, gainPoints: [.init(t: 0.3, db: -6)]),
            .init(id: "b", anchorSeconds: 0.1, lengthSeconds: 0.8, songFromSeconds: 3.1, loop: false, gainDb: -3,
                  fadeInSeconds: 0.1, fadeOutSeconds: 0.2, gainPoints: nil),
        ]
        request.music = MusicRenderInput(entry: Self.entry(duration: 6, ducking: false, fadeIn: 0.3, fadeOut: 0.3, segments: segments),
                                         assetURL: trackURL)
        let graph = try await CompositionBuilder().build(request)
        let lease = try #require(graph.musicLease)
        let bed = try MusicBedTests.readBed(lease.url)
        #expect(bed.count == 2 * lease.frames && lease.frames == Int((request.renderedDuration * 48_000).rounded()))
        print("music-bed-pin pipeline bed frames \(lease.frames) \(Self.fingerprint(bed))")
        withExtendedLifetime(graph) {}
        // With the voice muted the bed does not depend on the sped-up voice, whose staging can come out two ways from
        // run to run; this one is the same in every run.
        var muted = request
        muted.clipControls = ProjectClipControls(clipId: "c", speed: 1.25, muteSource: true)
        let quiet = try await CompositionBuilder().build(muted)
        let quietBed = try MusicBedTests.readBed(try #require(quiet.musicLease).url)
        print("music-bed-pin pipeline muted bed frames \(quietBed.count / 2) \(Self.fingerprint(quietBed))")
        withExtendedLifetime(quiet) {}
        let exporter = AVExporter(cleanupRegistry: directory.appendingPathComponent("Scratch"))
        for take in 0..<2 {
            let wetURL = try await exporter.stageEditedAudio(request, to: directory.appendingPathComponent("wet-\(take).wav"), includeMusic: true)
            let wet = try MusicBedTests.readBed(wetURL)
            #expect(wet.count == 2 * lease.frames)
            print("music-bed-pin pipeline wet take \(take) frames \(wet.count / 2) \(Self.fingerprint(wet))")
        }
    }
}
