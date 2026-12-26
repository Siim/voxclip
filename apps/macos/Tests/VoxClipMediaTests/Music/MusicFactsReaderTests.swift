@preconcurrency import AVFoundation
import CryptoKit
import Darwin
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia

/// Measuring music files (doc/spec/music.md §9.1): every format VoxClip takes, cut-off files, files that are not the one
/// asked for, and Stop. Every file is synthetic; nothing is played.
@Suite(.serialized, .offlineFixtures) struct MusicFactsReaderTests {
    static let dropTrack = SyntheticTracks.drop()

    static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    func facts(_ url: URL) async throws -> MusicFacts { try await MusicFactsReader.facts(of: url, sha256: Self.sha256(url)) }

    func expectDropTrack(_ facts: MusicFacts, _ name: String, tolerance: Double = 0.02) {
        #expect(abs((facts.beat.bpm ?? 0) - 120) <= 0.3, "\(name) bpm \(facts.beat.bpm ?? 0)")
        let drops = facts.moments.filter { $0.kind == .drop }.map(\.seconds)
        #expect(abs((nearest(10, in: drops) ?? 0) - 10) <= tolerance, "\(name) drops \(drops)")
        #expect(facts.beat.beatsPerBar == 4, "\(name)")
    }

    @Test(arguments: SyntheticFiles.Format.allCases)
    func formatsVoxClipAccepts(format: SyntheticFiles.Format) async throws {
        let scratch = Scratch()
        let url = scratch.file("drop.\(format.fileExtension)")
        try SyntheticFiles.write(Self.dropTrack, to: url, format: format)
        let facts = try await facts(url)
        // macOS 26 hands out the last FLAC block whole (4,608 frames), so a file of ours is up to a block longer there.
        let tolerance = format == .flac ? 4_608.0 / 48_000 : 0.05
        #expect(abs(facts.durationSeconds - 32) <= tolerance, "\(format) duration \(facts.durationSeconds)")
        #expect(facts.cutOff == nil, "\(format)")
        #expect(facts.sha256 == (try Self.sha256(url)))
        #expect(facts.frames > 0 && abs(Double(facts.frames) / 48_000 - facts.durationSeconds) <= 0.001)
        expectDropTrack(facts, format.rawValue)
    }

    @Test func monoAnd44kHz() async throws {
        let scratch = Scratch()
        let mono = scratch.file("mono.wav"), cd = scratch.file("cd.wav")
        try SyntheticFiles.write(Self.dropTrack.with(channels: 1), to: mono, format: .wav16)
        try SyntheticFiles.write(Self.dropTrack.with(rate: 44_100), to: cd, format: .wav16)
        expectDropTrack(try await facts(mono), "mono")
        let cdFacts = try await facts(cd)
        expectDropTrack(cdFacts, "44.1 kHz")
        #expect(cdFacts.sampleRate == 48_000)
    }

    /// The facts' frames are the frames the bed renderer decodes from the same file.
    @Test func framesAreTheRenderersDecodedFrames() async throws {
        let scratch = Scratch()
        for (name, track) in [("48k.wav", Self.dropTrack), ("cd.wav", Self.dropTrack.with(rate: 44_100))] {
            let url = scratch.file(name)
            try SyntheticFiles.write(track, to: url, format: .wav16)
            let facts = try await facts(url)
            let decoded = try await MusicBedRenderer.decodeStereo(url, upToSeconds: 40)
            #expect(facts.frames == decoded.count / 2, "\(name): facts \(facts.frames), renderer \(decoded.count / 2)")
        }
    }

    /// M14: the caller's digest must be the file's, before and after decoding.
    @Test func anotherFileIsRefused() async throws {
        let scratch = Scratch()
        let url = scratch.file("drop.wav")
        try SyntheticFiles.write(SyntheticTracks.click(bpm: 120, seconds: 3), to: url, format: .wav16)
        await #expect(throws: MusicFactsError.notTheGivenFile) { try await MusicFactsReader.facts(of: url, sha256: String(repeating: "ab", count: 32)) }
        await #expect(throws: MusicFactsError.self) { try await MusicFactsReader.facts(of: url, sha256: "abc") }
    }

    @Test func cutOffFileGivesWhatIsThereAndSaysSo() async throws {
        let scratch = Scratch()
        let whole = scratch.file("whole.wav"), cut = scratch.file("cut.wav")
        try SyntheticFiles.write(Self.dropTrack, to: whole, format: .wav16)
        try SyntheticFiles.cutOff(whole, keeping: 0.6, to: cut)
        let facts = try await facts(cut)
        let cutOff = try #require(facts.cutOff)
        #expect(abs(cutOff.promisedSeconds - 32) <= 0.01 && abs(cutOff.heldSeconds - facts.durationSeconds) <= 0.001)
        #expect(abs(facts.durationSeconds - 19.2) <= 0.1)
        #expect(facts.summary.contains("cut off"))
        let drops = facts.moments.filter { $0.kind == .drop }.map(\.seconds)
        #expect(abs((nearest(10, in: drops) ?? 0) - 10) <= 0.02)
        #expect(facts.moments.last { $0.kind == .ending }?.ending == .fileStops)
    }

    /// Minor 2: more than 64 KiB of metadata before the audio, and 0.2 s missing: still seen.
    @Test func cutOffBehindLargeMetadataAndASmallLoss() async throws {
        let scratch = Scratch()
        let samples = SyntheticTracks.click(bpm: 120, seconds: 4).allSamples()
        let plain = try WAVFile.data(interleaved: samples, encoding: .pcm16)
        var bytes = Data(plain.prefix(36))
        bytes.append(contentsOf: Array("LIST".utf8)); bytes.append(contentsOf: withUnsafeBytes(of: UInt32(100_000).littleEndian) { Array($0) })
        bytes.append(Data(count: 100_000))
        bytes.append(plain.suffix(from: 36))
        withUnsafeBytes(of: UInt32(bytes.count - 8).littleEndian) { bytes.replaceSubrange(4..<8, with: $0) }
        let url = scratch.file("metadata.wav")
        try bytes.prefix(bytes.count - Int(0.2 * 48_000) * 4).write(to: url)
        let facts = try await facts(url)
        let cutOff = try #require(facts.cutOff)
        #expect(abs(cutOff.promisedSeconds - 4) <= 0.001 && abs(cutOff.heldSeconds - 3.8) <= 0.001, "\(cutOff), read \(facts.durationSeconds) s")
    }

    /// M13: a compressed file cut in the middle either decodes to its end or gives no facts.
    @Test func cutOffCompressedFile() async throws {
        let scratch = Scratch()
        let whole = scratch.file("whole.m4a"), cut = scratch.file("cut.m4a")
        try SyntheticFiles.write(Self.dropTrack, to: whole, format: .aac)
        try SyntheticFiles.cutOff(whole, keeping: 0.6, to: cut)
        do {
            let facts = try await facts(cut)
            #expect(facts.durationSeconds < 31 || facts.cutOff != nil)
        } catch let error as MusicFactsError {
            if case .unreadable = error {} else { Issue.record("unexpected \(error)") }
        }
    }

    @Test func notAudioIsRefused() async throws {
        let scratch = Scratch()
        let url = scratch.file("noise.mp3")
        try Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 7919) }).write(to: url)
        await #expect(throws: MusicFactsError.self) { try await facts(url) }
    }

    /// M13: the ceiling is the app's 1 800 s, also for a file 0.25 s over it.
    @Test func longerThanThirtyMinutesIsRefused() async throws {
        let scratch = Scratch()
        let url = scratch.file("long.wav")
        try WAVFile.write([Float](repeating: 0, count: 1_800 * 8_000 + 2_000), to: url, channels: 1, rate: 8_000, encoding: .pcm16)
        await #expect(throws: MusicFactsError.self) { try await facts(url) }
    }

    /// Review 2 blocker 7 through the reader: digital silence in a generated PCM WAV is measured as silence.
    @Test func digitalSilenceInAFileIsMeasured() async throws {
        let scratch = Scratch()
        let url = scratch.file("gap.wav")
        var samples = SyntheticTracks.click(bpm: 120, seconds: 10).allSamples()
        for index in (2 * 96_000)..<(2 * 192_000) { samples[index] = 0 }
        try WAVFile.write(samples, to: url, encoding: .pcm16)
        let facts = try await facts(url)
        #expect(facts.silences.contains { $0.startSeconds <= 2.05 && $0.endSeconds >= 3.95 }, "\(facts.silences)")
    }

    @Test func sameFileSameFacts() async throws {
        let scratch = Scratch()
        let url = scratch.file("drop.m4a")
        try SyntheticFiles.write(Self.dropTrack, to: url, format: .aac)
        let first = try await facts(url).json()
        let second = try await facts(url).json()
        #expect(first == second)
    }

    // MARK: - Stop

    /// A 30-minute 8 kHz mono PCM WAV of silence: a long read (the review's long.wav).
    static func longFile(_ scratch: Scratch) throws -> (URL, String) {
        let url = scratch.file("long.wav")
        try WAVFile.write([Float](repeating: 0, count: 1_799 * 8_000), to: url, channels: 1, rate: 8_000, encoding: .pcm16)
        return (url, try sha256(url))
    }

    /// Review 2 blocker 1: 50 Stops in a row at different moments of a long read (digest, opening, decoding). The reader is
    /// only ever touched by its own queue job, so none of them crashes; each caller gets `CancellationError`, once, and no
    /// late result reaches it.
    @Test(.timeLimit(.minutes(5))) func fiftyStopsInARowNeverCrash() async throws {
        let scratch = Scratch()
        let (url, digest) = try Self.longFile(scratch)
        var stopped = 0, finished = 0
        let clock = ContinuousClock(), start = clock.now
        for index in 0..<50 {
            let task = Task { try await MusicFactsReader.features(of: url, sha256: digest) }
            try await Task.sleep(for: .milliseconds(index % 10 == 0 ? 0 : 15 * (index % 25)))
            task.cancel()
            do {
                _ = try await task.value
                finished += 1
            } catch is CancellationError {
                stopped += 1
            }
        }
        print("music-facts-stops \(stopped) stopped, \(finished) finished, in \(clock.now - start)")
        #expect(stopped + finished == 50 && stopped >= 45, "stopped \(stopped), finished \(finished)")
        // Afterwards the reader still measures a file to its end.
        let short = scratch.file("short.wav")
        try WAVFile.write(SyntheticTracks.click(bpm: 120, seconds: 3).allSamples(), to: short, encoding: .pcm16)
        let measured = try await MusicFactsReader.features(of: short, sha256: try Self.sha256(short))
        #expect(abs(measured.features.durationSeconds - 3) <= 0.01)
    }

    /// Stop answers the caller at once and once, and drops the job's result when it comes later.
    @Test func aLateResultIsDropped() async throws {
        final class Ended: @unchecked Sendable {
            private let lock = NSLock()
            private var ended = false
            func set() { lock.withLock { ended = true } }
            var isSet: Bool { lock.withLock { ended } }
        }
        let gate = DispatchSemaphore(value: 0)
        let ended = Ended()
        let task = Task {
            try await MediaReadQueue.runStoppable({ stop -> Int in
                gate.wait()
                return stop.isStopped ? 2 : 1
            }, whenDone: { ended.set() })
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!ended.isSet, "the caller was answered while the job still ran")
        gate.signal()
        for _ in 0..<6_000 where !ended.isSet { try await Task.sleep(for: .milliseconds(10)) }
        #expect(ended.isSet)
        let early = Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MediaReadQueue.runStoppable({ _ in 1 }, whenDone: {})
        }
        await #expect(throws: CancellationError.self) { _ = try await early.value }
    }

    /// Review 2 blocker 2: a pipe named like a WAV, with a writer connected and idle, is refused when opened, before any
    /// read can wait on it.
    @Test(.timeLimit(.minutes(1))) func aPipeIsNeverRead() async throws {
        let scratch = Scratch()
        let url = scratch.file("wait.wav")
        try #require(mkfifo(url.path, 0o600) == 0)
        let writer = open(url.path, O_RDWR | O_NONBLOCK)
        try #require(writer >= 0)
        defer { close(writer) }
        await #expect(throws: MusicFactsError.unreadable("not a regular file")) {
            try await MusicFactsReader.features(of: url, sha256: String(repeating: "ab", count: 32))
        }
        let folder = scratch.file("folder.wav")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        await #expect(throws: MusicFactsError.self) { try await MusicFactsReader.features(of: folder, sha256: String(repeating: "ab", count: 32)) }
    }

    /// At most two files are measured at once; a third waits, and a Stop while it waits answers at once.
    @Test(.timeLimit(.minutes(2))) func atMostTwoFilesAtOnce() async throws {
        let slots = MusicFactsSlots(count: 2)
        let first = try await slots.lease(), second = try await slots.lease()
        #expect(await slots.held == 2)
        let third = Task { try await slots.lease() }
        while await slots.waitingCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        third.cancel()
        await #expect(throws: CancellationError.self) { _ = try await third.value }
        #expect(await slots.waitingCount == 0)
        let fourth = Task { try await slots.lease() }
        while await slots.waitingCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        first.begin()
        first.end()
        #expect(await slots.held == 2, "a job still holds the first file's slot")
        first.end()
        let handed = try await fourth.value
        #expect(await slots.held == 2)
        #expect(await slots.mostHeld <= 2)
        second.end(); handed.end()
        while await slots.held > 0 { try await Task.sleep(for: .milliseconds(5)) }
    }
}
