import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// The shared vectors in shared/fixtures/music/music-facts (written by `vectorsAreWrittenWhenAsked`) still match the code:
/// what a second implementation is checked against. On this build everything matches exactly, digests included; another platform
/// matches samples to 1e−6, levels to 0.01 dB, coefficients and lanes to 1e−12 absolute + 1e−6 relative, and the rest
/// (event kinds, order, bar sources, cut choices, segment frames) exactly.
@Suite("Music facts shared vectors", .offlineFixtures)
struct VectorTests {
    func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(type, from: FixtureLoader.data("fixtures/music/music-facts/" + name))
    }

    @Test func theyStayUnder200Kilobytes() throws {
        let sizes = try MusicFactsVectors.files.map { try FixtureLoader.data("fixtures/music/music-facts/" + $0).count }
        #expect(sizes.reduce(0, +) < 200_000, "\(sizes)")
    }

    /// The generator: with VOXCLIP_MUSIC_FACTS_VECTORS set to a folder, writes the vectors there (doc/spec/music.md §9.6).
    @Test func vectorsAreWrittenWhenAsked() throws {
        guard let folder = ProcessInfo.processInfo.environment["VOXCLIP_MUSIC_FACTS_VECTORS"], !folder.isEmpty else { return }
        try MusicFactsVectors.write(to: URL(fileURLWithPath: folder, isDirectory: true))
    }

    @Test func stageAFromPCM() throws {
        let vectors = try load(MusicFactsVectors.StageA.self, "stage-a.json")
        for pair in vectors.jsRound { #expect(EditingPrimitives.jsRound(pair[0]) == pair[1], "jsRound(\(pair[0]))") }
        #expect(vectors.jsRound.contains { $0[0] == 0.49999999999999994 && $0[1] == 0 })
        #expect(vectors.cases.count == 2)
        for item in vectors.cases {
            #expect(MusicFeatures.hop(rate: item.rate) == item.hop)
            #expect(MusicBands.sections(rate: item.rate).map { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] } == item.sections)
            let samples = try MusicFactsVectors.floats(item.samples)
            #expect(samples == (item.channels == 1 ? MusicFactsVectors.monoInput() : MusicFactsVectors.stereoInput()))
            let features = try MusicFactsVectors.stageAFeatures(samples, rate: item.rate, channels: item.channels, split: item.splitFrame)
            #expect(MusicFactsVectors.Lanes(features) == item.lanes, "\(item.name)")
            #expect(item.splitFrame % item.hop != 0 && features.sampleFrames % item.hop != 0, "a split and an end inside a hop")
        }
    }

    @Test func stageBFromLanes() throws {
        let vectors = try load(MusicFactsVectors.StageB.self, "stage-b.json")
        #expect(vectors.cases.map(\.name) == (try MusicFactsVectors.stageBInputs().map(\.name)))
        for item in vectors.cases {
            let facts = try MusicFactsAnalyzer.analyze(try item.lanes.features(), sha256: item.sha256)
            #expect(facts == item.facts, "\(item.name)")
            #expect(facts.summary == item.summary, "\(item.name)")
        }
        let stored = try MusicFactsVectors.stageBInputs()
        for (item, input) in zip(vectors.cases, stored) { #expect(item.lanes == input.lanes, "\(item.name): the track itself changed") }
    }

    @Test func soundsAndABed() throws {
        let vectors = try load(MusicFactsVectors.Sounds.self, "sounds.json")
        #expect(vectors.sounds.map(\.settings.kind) == BuiltInSound.allCases)
        for item in vectors.sounds {
            let sound = BuiltInSounds.make(item.settings)
            #expect(sound.frames == item.frames)
            #expect(BuiltInSounds.noiseSequence(item.settings, count: 4).map { String($0, radix: 16) } == item.noise)
            #expect(MusicFactsVectors.pick(sound.samples) == item.samples, "\(item.settings.kind)")
            #expect(sound.levels == item.levels)
            if vectors.build == MusicFactsVectors.build { #expect(MusicFactsVectors.sha256(sound.samples) == item.sha256, "same build, same bytes") }
        }
        let bed = try SoundBed.render(vectors.bed.placements, lengthSeconds: vectors.bed.lengthSeconds)
        #expect(bed.frames == vectors.bed.frames)
        #expect(MusicFactsVectors.pick(bed.samples) == vectors.bed.samples)
        #expect(bed.levels == vectors.bed.levels && bed.trimmed == vectors.bed.trimmed && bed.skipped == vectors.bed.skipped)
        #expect(bed.overFullScaleDb == vectors.bed.overFullScaleDb && bed.overFullScaleDb != nil)
        if vectors.build == MusicFactsVectors.build { #expect(MusicFactsVectors.sha256(bed.samples) == vectors.bed.sha256) }
    }
}
