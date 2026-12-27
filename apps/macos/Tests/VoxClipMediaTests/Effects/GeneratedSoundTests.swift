import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
import VoxClipCore
@testable import VoxClipMedia

/// The six built-in sounds (`source: generated`) in a preview or export (package 6c): made in memory from their settings
/// and then mixed exactly as a bundled file is. Nothing is played aloud: every check reads samples.
@Suite(.serialized, .offlineFixtures) struct GeneratedSoundTests {
    static let rate = 48_000.0

    /// A generated sound of `kind` at `start`, `seconds` long, in an item of at least 0.05 s.
    static func generated(_ id: String, _ kind: ClipEffect.Sound.Kind, at start: Double, seconds: Double, gainDb: Double = 0,
                          brightness: Double = 0.5, pan: Double = 0) -> ClipEffect {
        let settings = ClipEffect.Sound.Settings(lengthSeconds: seconds, brightness: brightness, pan: pan,
                                                 peakDb: BuiltInSound(rawValue: kind.rawValue)!.defaultPeakDb)
        return ClipEffect(id: id, clipId: nil, kind: .sound, start: start, end: start + max(seconds, 0.05),
                          sound: .generated(kind, settings: settings, title: kind.rawValue.capitalized), gainDb: gainDb)
    }

    /// The recipe's samples for `effect`, built from its settings here (not through the code under test).
    static func recipe(_ effect: ClipEffect) -> [Float] {
        let sound = effect.sound!, values = sound.settings!
        return BuiltInSounds.make(SoundSettings(BuiltInSound(rawValue: sound.kind!.rawValue)!, lengthSeconds: values.lengthSeconds,
                                                brightness: values.brightness, pitchSemitones: values.pitchSemitones, pan: values.pan,
                                                peakDb: values.peakDb, variation: values.variation)).samples
    }

    /// The six, one after another within the 2 s fixture, none overlapping.
    static let six = [generated("fx-tick", .tick, at: 0.05, seconds: 0.01), generated("fx-pop", .pop, at: 0.15, seconds: 0.08),
                      generated("fx-whoosh", .whoosh, at: 0.3, seconds: 0.2, pan: -0.5), generated("fx-riser", .riser, at: 0.55, seconds: 0.3),
                      generated("fx-hit", .hit, at: 0.9, seconds: 0.35, gainDb: -3), generated("fx-chime", .chime, at: 1.3, seconds: 0.6)]

    /// `effects` laid out as the render should: each at frame round(start × 48000), at its gain (+ `follow` dB).
    static func expected(_ effects: [ClipEffect], frames: Int, follow: Double = 0) -> [Float] {
        var result = [Float](repeating: 0, count: 2 * frames)
        for effect in effects {
            let samples = recipe(effect), start = Int((effect.start * rate).rounded())
            let gain = Float(pow(10, ((effect.gainDb ?? 0) + follow) / 20))
            for index in samples.indices where 2 * start + index < result.count { result[2 * start + index] += samples[index] * gain }
        }
        return result
    }

    static func largestDifference(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).map { abs($0 - $1) }.max() ?? .infinity
    }

    static func hash(_ samples: [Float]) -> String {
        samples.withUnsafeBytes { SHA256.hash(data: Data($0)) }.map { String(format: "%02x", $0) }.joined()
    }

    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-sounds-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: One path

    /// The six with the voice muted (decisions 1 and 2): in the mix a preview plays and an export encodes, each starts at
    /// frame round(start × 48000) and is its recipe's samples at its gain, sample exact; nothing else sounds.
    @Test func theSixPlaySampleExactWithTheVoiceMuted() async throws {
        let source = try await NativeMediaFixtures.shared.file()
        var request = EffectRenderTests.request(source, effects: Self.six)
        request.clipControls = ProjectClipControls(clipId: "c", muteSource: true)
        let graph = try await CompositionBuilder().build(request)
        let mixed = try await EffectRenderTests.interleavedMix(graph.composition, tracks: graph.mixedAudioTracks, mix: graph.audioMix)
        try #require(mixed.count >= 2 * 96_000)
        let expected = Self.expected(Self.six, frames: mixed.count / 2)
        #expect(Self.largestDifference(mixed, expected) < 1e-6, "largest difference \(Self.largestDifference(mixed, expected))")
        #expect(expected.contains { $0 != 0 })
    }

    /// The six beside the voice and a music bed, through the export's own audio staging (a float WAV): the file is the mix
    /// without them plus the six, so the voice and the bed are untouched. The bed measured the voice, so the sounds follow
    /// it by (speech level − (−20 dBFS)) dB, as the recipes' peaks were set under a voice at −20 dBFS (decision 5).
    @Test func theSixBesideVoiceAndMusicInTheExportsAudio() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await NativeMediaFixtures.shared.file()
        let track = directory.appendingPathComponent("bed.caf")
        try MusicBedTests.caf(MusicBedTests.noise(frames: 3 * 48_000, amplitude: 0.25), channels: 2, to: track)
        let music = ProjectMusic(id: "music-a", clipId: nil, asset: MusicAsset(file: "p/music-test.wav", sha256: String(repeating: "a", count: 64),
                                                                               durationSeconds: 3),
                                 source: .file, title: "test", license: .own, gainDb: -20, ducking: true, fadeInSeconds: 0.5,
                                 fadeOutSeconds: 1.5, startOffsetSeconds: 0)
        var plain = EffectRenderTests.request(source, effects: [])
        plain.music = MusicRenderInput(entry: music, assetURL: track)
        var sounds = plain
        sounds.effects = ClipEffectsRenderInput(effects: Self.six, soundURLs: [:])
        let exporter = AVExporter(cleanupRegistry: directory.appendingPathComponent("Scratch"))
        let dry = try MusicBedTests.readBed(try await exporter.stageEditedAudio(plain, to: directory.appendingPathComponent("plain.wav"), includeMusic: true))
        let wet = try MusicBedTests.readBed(try await exporter.stageEditedAudio(sounds, to: directory.appendingPathComponent("sounds.wav"), includeMusic: true))
        try #require(wet.count == dry.count && dry.count >= 2 * 96_000)
        let speech = try #require(try await CompositionBuilder().build(sounds).musicLease?.speechDb)
        let expected = Self.expected(Self.six, frames: dry.count / 2, follow: speech + 20)
        let added = zip(wet, dry).map { $0 - $1 }
        #expect(Self.largestDifference(added, expected) < 1e-5, "largest difference \(Self.largestDifference(added, expected)), speech \(speech) dBFS")
    }

    /// A cut before, over and after a sound, and clip speeds 0.75 and 1.5 (decision 1): the sound starts where its start
    /// maps to on the rendered timeline and plays its own samples at its own pitch, as a bundled file does.
    @Test(arguments: ["cut before", "cut over", "cut after", "speed 0.75", "speed 1.5"]) func placedWhereItsStartPlays(_ change: String) async throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await NativeMediaFixtures.shared.file()
        let riser = Self.generated("fx-riser", .riser, at: 1.0, seconds: 0.4, gainDb: -2)
        var request = EffectRenderTests.request(source, effects: [riser])
        let s = { (seconds: Double) in Int64((seconds * Self.rate).rounded()) }
        let kept: [(Double, Double)] = switch change {
        case "cut before": [(0, 0.2), (0.4, 2)]
        case "cut over": [(0, 0.95), (1.05, 2)]
        case "cut after": [(0, 1.6), (1.8, 2)]
        default: [(0, 2)]
        }
        request.plan = EditPlan(sampleRate: Self.rate, totalSamples: 96_000, kept: kept.map { MediaInterval(startSample: s($0.0), endSample: s($0.1)) })
        if change.hasPrefix("speed") { request.clipControls = ProjectClipControls(clipId: "c", speed: Double(change.dropFirst(6))!) }
        let graph = try await CompositionBuilder(scratchRoot: root).build(request)
        let track = try MusicBedTests.readBed(try #require(graph.effectsLease).url)
        let at = request.speedTiming.rendered(request.timeline.mapTime(riser.start))
        var placed = riser
        placed.start = at
        let expected = Self.expected([placed], frames: track.count / 2)
        #expect(Self.largestDifference(track, expected) == 0, "\(change): starts at \(at) s, largest difference \(Self.largestDifference(track, expected))")
    }

    /// A project that names a generated sound the Mac can't make (a kind from a newer VoxClip is refused when the project
    /// opens, so here: every setting at its edge) still makes one: the settings are clamped, never an error.
    @Test func everySettingMakesASound() async throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await NativeMediaFixtures.shared.file()
        var edge = Self.generated("fx-edge", .whoosh, at: 0.5, seconds: 0.15, brightness: 1, pan: 1)
        edge.sound?.settings?.pitchSemitones = -12
        edge.sound?.settings?.peakDb = -1
        edge.sound?.settings?.variation = Int(Int32.max)
        let graph = try await CompositionBuilder(scratchRoot: root).build(EffectRenderTests.request(source, effects: [edge]))
        let track = try MusicBedTests.readBed(try #require(graph.effectsLease).url)
        #expect(Self.largestDifference(track, Self.expected([edge], frames: track.count / 2)) == 0)
    }

    // MARK: Old projects

    /// A project without generated sounds mixes the same bytes as before package 6c: a bundled pop with an edited fade
    /// and a bleep give the effects track they gave (its SHA-256 recorded before the change), and a project without
    /// effects has no effects track at all.
    @Test func anOldProjectMixesTheSameBytes() async throws {
        let source = try await NativeMediaFixtures.shared.file()
        let shared = try SharedResources.locate()
        let bleep = ClipEffect(id: "fx-bleep-1", clipId: nil, kind: .bleep, start: 0.5, end: 1.0, wordIds: ["w1"])
        var pop = ClipEffect(id: "fx-sound-1", clipId: nil, kind: .sound, start: 1.2, end: 1.3,
                             sound: .init(source: .bundled, id: "pop", durationSeconds: 0.12, title: "Pop", license: "cc0"), gainDb: -4)
        pop.fadeOutSeconds = 0.04
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-sounds-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = EffectRenderTests.request(source, effects: [bleep, pop],
                                                soundURLs: [pop.id: ClipEffectsRenderInput.bundledSoundURL("pop", shared: shared)])
        let graph = try await CompositionBuilder(scratchRoot: root).build(request)
        let track = try MusicBedTests.readBed(try #require(graph.effectsLease).url)
        print("old project effects track: \(Self.hash(track))")
        #expect(Self.hash(track) == "33159ba991b297a0e25e5fd5908846984b10d75a9409e09a9e705dcd984134c2")
        let plain = try await CompositionBuilder(scratchRoot: root).build(EffectRenderTests.request(source, effects: []))
        #expect(plain.effectsTrack == nil && plain.effectsLease == nil)
    }

    /// A real file (review of 6c): the six with the voice muted, in an MP4 exported with loudness off and decoded. AAC is
    /// lossy, so over each sound's own span the decoded samples must correlate with the preview's mix at zero lag, 0.9 or
    /// more (the review measured 0.912 for the 10 ms tick and 0.993 to 1.000 for the rest), and better than at any shift
    /// within ±2 ms.
    @Test func theSixInADecodedMP4MatchThePreview() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await NativeMediaFixtures.shared.file()
        var request = EffectRenderTests.request(source, effects: Self.six)
        request.clipControls = ProjectClipControls(clipId: "c", muteSource: true)
        let graph = try await CompositionBuilder(scratchRoot: directory).build(request)
        let preview = try await EffectRenderTests.interleavedMix(graph.composition, tracks: graph.mixedAudioTracks, mix: graph.audioMix)
        let movie = directory.appendingPathComponent("six.mp4")
        _ = try await AVExporter(cleanupRegistry: directory.appendingPathComponent("Scratch"))
            .export(ExportJob(render: request, outputURL: movie, loudness: .off)) { _ in }
        let decoded = try await MusicBedTests.decodedAudio(movie)
        for effect in Self.six {
            let first = Int((effect.start * Self.rate).rounded()), count = Int(((effect.sound?.durationSeconds ?? 0) * Self.rate).rounded())
            func correlation(_ lag: Int) -> Double {
                var both = 0.0, previewEnergy = 0.0, decodedEnergy = 0.0
                for frame in first..<(first + count) {
                    for channel in 0..<2 {
                        let index = 2 * (frame + lag) + channel
                        let p = Double(preview[2 * frame + channel]), d = index >= 0 && index < decoded.count ? Double(decoded[index]) : 0
                        both += p * d; previewEnergy += p * p; decodedEnergy += d * d
                    }
                }
                return both / max(1e-12, (previewEnergy * decodedEnergy).squareRoot())
            }
            let atZero = correlation(0)
            let best = (-96...96).max { correlation($0) < correlation($1) } ?? 0
            #expect(atZero >= 0.9 && best == 0, "\(effect.id): \(atZero) at zero lag, best lag \(best)")
        }
    }

    // MARK: Cost

    /// What making a sound costs a preview (decision 4), measured: a 30 s riser made alone (the recipe's longest; a
    /// project holds at most 10 s), and a preview's composition with a 10 s riser beside the same without it, each the
    /// median of 7 runs after a warm-up, with the load. Runs with VOXCLIP_SOUND_COST=1; an optimized build expects the
    /// 10 s riser to add at most 50 ms.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_SOUND_COST"] == "1"))
    func whatALongRiserCostsAPreview() async throws {
        func median(_ body: () async throws -> Void) async rethrows -> Double {
            try await body()
            var times: [Double] = []
            for _ in 0..<7 {
                let start = ContinuousClock.now
                try await body()
                let spent = ContinuousClock.now - start
                times.append(Double(spent.components.seconds) + Double(spent.components.attoseconds) / 1e18)
            }
            return times.sorted()[3]
        }
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let thirty = SoundSettings(.riser, lengthSeconds: 30)
        let made = await median { _ = BuiltInSounds.samples(thirty) }
        let measured = await median { _ = BuiltInSounds.make(thirty) }
        #expect(BuiltInSounds.samples(thirty) == BuiltInSounds.make(thirty).samples)
        let source = try await NativeMediaFixtures.shared.file()
        var plain = EffectRenderTests.request(source, effects: [])
        var riser = EffectRenderTests.request(source, effects: [Self.generated("fx-riser", .riser, at: 0.1, seconds: 10)])
        plain.forPreview = true; riser.forPreview = true
        let without = try await median { _ = try await CompositionBuilder(scratchRoot: root).build(plain) }
        let with = try await median { _ = try await CompositionBuilder(scratchRoot: root).build(riser) }
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        print(String(format: "sound cost: a 30 s riser made in %.1f ms (%.1f ms with its levels measured); a preview built in %.1f ms without and %.1f ms with a 10 s riser (%+.1f ms); load %.0f %.0f %.0f",
                     made * 1000, measured * 1000, without * 1000, with * 1000, (with - without) * 1000, load[0], load[1], load[2]))
        #if !DEBUG
        #expect(with - without <= 0.05)
        #endif
    }
}

#if DEBUG
extension GeneratedSoundTests {
    /// Each setting is made once while a composition is built, off the main actor even when the build runs on it
    /// (decision 4): two pops with the same settings and a chime make two sounds.
    @MainActor @Test func eachSettingIsMadeOnceOffTheMainActor() async throws {
        let source = try await NativeMediaFixtures.shared.file()
        let effects = [Self.generated("fx-a", .pop, at: 0.2, seconds: 0.1), Self.generated("fx-b", .pop, at: 0.6, seconds: 0.1),
                       Self.generated("fx-c", .chime, at: 1.0, seconds: 0.5)]
        let made = Mutex<[(kind: String, onMain: Bool)]>([])
        EffectAudio.making.withLock { $0 = { settings in made.withLock { $0.append((settings.kind.rawValue, Thread.isMainThread)) } } }
        defer { EffectAudio.making.withLock { $0 = nil } }
        _ = try await CompositionBuilder().build(EffectRenderTests.request(source, effects: effects))
        let log = made.withLock { $0 }
        #expect(log.map(\.kind).sorted() == ["chime", "pop"], "\(log)")
        #expect(!log.contains { $0.onMain }, "made on the main actor: \(log)")
    }

    /// What the hook below saw (a class: a closure kept past the test never holds a local Mutex).
    final class Made: Sendable { let kinds = Mutex<[String]>([]) }

    /// Sounds past the end cost nothing (review of 6c): a sound that starts after the output is left out before any is
    /// made; the one inside is made and mixed as before.
    @Test func aSoundAfterTheEndIsNeverMade() async throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await NativeMediaFixtures.shared.file()
        let effects = [Self.generated("fx-in", .pop, at: 0.5, seconds: 0.1), Self.generated("fx-after", .chime, at: 2.5, seconds: 1)]
        let made = Made()
        EffectAudio.making.withLock { $0 = { settings in made.kinds.withLock { $0.append(settings.kind.rawValue) } } }
        defer { EffectAudio.making.withLock { $0 = nil } }
        let graph = try await CompositionBuilder(scratchRoot: root).build(EffectRenderTests.request(source, effects: effects))
        #expect(made.kinds.withLock { $0 } == ["pop"])
        #expect(graph.effectsLease != nil)
    }

    /// Stop while the sounds are made: the build ends with `CancellationError` and leaves no effects track behind.
    @Test func stopWhileTheSoundsAreMade() async throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await NativeMediaFixtures.shared.file()
        let risers = (0..<8).map { Self.generated("fx-riser-\($0)", .riser, at: 0.2 * Double($0), seconds: 10, brightness: Double($0) / 8) }
        let started = Mutex(false)
        EffectAudio.making.withLock { $0 = { _ in started.withLock { $0 = true } } }
        defer { EffectAudio.making.withLock { $0 = nil } }
        let task = Task { _ = try await CompositionBuilder(scratchRoot: root).build(EffectRenderTests.request(source, effects: risers)) }
        let end = Date().addingTimeInterval(60)
        while !started.withLock({ $0 }), Date() < end { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        #expect(started.withLock { $0 }, "stopped while making")
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!left.contains { $0.hasPrefix("voxclip-effects-") }, "\(left)")
    }
}
#endif
