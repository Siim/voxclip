import CryptoKit
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore
@testable import VoxClipMedia

/// Facts kept beside the track (doc/spec/music.md §9.3): measured once, read back while they fit, measured again when
/// the kept file is of another method or holds numbers that make no sense.
@Suite(.serialized, .offlineFixtures) struct MusicFactsStoreTests {
    @Test func factsAreKeptBesideTheAssetAndMeasuredAgainWhenOdd() async throws {
        let scratch = Scratch()
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": scratch.url.path], home: scratch.url)
        let projectId = "5b7e0f7a-3c1d-4b8e-9a51-2f6d0c8e4a11"
        var asset = MusicAsset(file: "\(projectId)/music-kept.wav", sha256: String(repeating: "0", count: 64), durationSeconds: 3)
        let file = MusicRenderInput.url(for: asset, dataRoot: locations.root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try WAVFile.write(SyntheticTracks.click(bpm: 120, seconds: 3).allSamples(), to: file, encoding: .pcm16)
        asset.sha256 = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        let kept = MusicFactsStore.url(for: asset, in: locations)
        #expect(kept.deletingLastPathComponent() == file.deletingLastPathComponent())
        #expect(kept.lastPathComponent == "music-kept.wav.\(asset.sha256).\(MusicFactsMethod.identifier).json")
        #expect(MusicFactsStore.kept(for: asset, in: locations) == nil)

        let measured = try await MusicFactsReader.facts(for: asset, in: locations)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(MusicFactsStore.kept(for: asset, in: locations) == measured)
        // Read back, not measured: a changed level in the kept file comes back as it is.
        var edited = measured
        edited.loudDb = -3
        try MusicFactsStore.keep(edited, for: asset, in: locations)
        #expect(try await MusicFactsReader.facts(for: asset, in: locations) == edited)
        // Odd numbers or another method: measured again and kept anew.
        var odd = measured
        odd.silences = [MusicSilence(startSeconds: 2, endSeconds: 1)]
        try odd.json().write(to: kept)
        #expect(MusicFactsStore.kept(for: asset, in: locations) == nil)
        #expect(try await MusicFactsReader.facts(for: asset, in: locations) == measured)
        var old = measured
        old.method = "music-facts-2"
        try old.json().write(to: kept)
        #expect(try await MusicFactsReader.facts(for: asset, in: locations) == measured)
        #expect(MusicFactsStore.kept(for: asset, in: locations) == measured)
        // Facts of another file are never kept for this one.
        var other = measured
        other.sha256 = String(repeating: "1", count: 64)
        #expect(throws: MusicFactsError.notTheGivenFile) { try MusicFactsStore.keep(other, for: asset, in: locations) }
    }

    /// Review 3, finding 3: kept facts are given only while the file is the one the project names. On a hit the file
    /// goes through the same stoppable digest pass, in a measuring slot, as a measurement: an eight-second tone
    /// overwritten with eight seconds of zeros is refused, so is a deleted file, and a Stop answers before any read.
    @Test func keptFactsAreGivenOnlyForTheirFile() async throws {
        let scratch = Scratch()
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": scratch.url.path], home: scratch.url)
        var asset = MusicAsset(file: "5b7e0f7a-3c1d-4b8e-9a51-2f6d0c8e4a11/music-tone.wav", sha256: String(repeating: "0", count: 64),
                               durationSeconds: 8)
        let file = MusicRenderInput.url(for: asset, dataRoot: locations.root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tone = (0..<(48_000 * 8)).map { Float(0.25 * sin(Double($0) * .pi / 62)) }
        try WAVFile.write(tone, to: file, channels: 1, encoding: .pcm16)
        asset.sha256 = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        let measured = try await MusicFactsReader.facts(for: asset, in: locations)
        #expect(MusicFactsStore.kept(for: asset, in: locations) == measured)
        #expect(try await MusicFactsReader.facts(for: asset, in: locations) == measured)

        try WAVFile.write([Float](repeating: 0, count: tone.count), to: file, channels: 1, encoding: .pcm16)
        #expect(MusicFactsStore.kept(for: asset, in: locations) == measured, "the kept file itself still reads")
        await #expect(throws: MusicFactsError.notTheGivenFile) { try await MusicFactsReader.facts(for: asset, in: locations) }
        try FileManager.default.removeItem(at: file)
        await #expect(throws: MusicFactsError.unreadable("the file cannot be opened")) {
            try await MusicFactsReader.facts(for: asset, in: locations)
        }

        try WAVFile.write(tone, to: file, channels: 1, encoding: .pcm16)
        #expect(try await MusicFactsReader.facts(for: asset, in: locations) == measured)
        let stopped = Task { () -> MusicFacts in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MusicFactsReader.facts(for: asset, in: locations)
        }
        await #expect(throws: CancellationError.self) { _ = try await stopped.value }
    }
}
