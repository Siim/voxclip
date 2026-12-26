import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Scene plan package 5, step 5: music_facts says what is in the clip's music (or a track find_music found) in the facts'
/// own summary, and place_music_moment puts a moment of the track on a word through `MusicPlacer`: one change row with
/// Keep and Undo, a refusal in the placer's own words. Only music the project or the library already has; the facts come
/// from the app (`MusicFactsReader` there), here from a stand-in that measures nothing.
@Suite(.offlineFixtures) @MainActor struct AgentSceneMusicTests {
    typealias Rows = AgentSceneRowsTests
    static let digest = String(repeating: "b", count: 64)

    /// 30 s at −40 dBFS with digital silence from 20 to 22 s.
    static func facts() throws -> MusicFacts {
        let values: [Float] = (0..<3_000).map { (2_000..<2_200).contains($0) ? 0 : 0.01 }
        let features = try MusicFeatures(validating: 48_000, hopFrames: 480, sampleFrames: 3_000 * 480, whole: values,
                                         bands: Array(repeating: values, count: 6), peak: 0.1)
        return try MusicFactsAnalyzer.analyze(features, sha256: digest)
    }

    static func track(_ project: Project, clipId: String? = "clip-two", fadeIn: Double = 0.5) -> ProjectMusic {
        ProjectMusic(id: "music-track", clipId: clipId, asset: MusicAsset(file: "\(project.id)/music-test.wav", sha256: digest, durationSeconds: 30),
                     source: .file, title: "Test track", license: .own, gainDb: -20, ducking: true, fadeInSeconds: fadeIn, startOffsetSeconds: 0)
    }

    /// The scene fixture with `track` under clip-two.
    static func project(fadeIn: Double = 0.5) throws -> Project {
        let project = try SceneToolCallTests.project()
        return try MusicProject.setting(track(project, fadeIn: fadeIn), clipId: "clip-two", in: project)
    }

    static func host() throws -> Rows.PageHost {
        let host = Rows.PageHost()
        host.music.withLock { $0[digest] = try? Self.facts() }
        return host
    }

    static func call(_ tool: SceneTool, _ arguments: JSONValue, _ project: Project, _ host: Rows.PageHost) async throws -> SceneTools.Answer {
        try await SceneTools.call(tool, arguments: arguments, project: project, shared: SharedResources.locate(), host: host.host)
    }

    static func refusal(_ tool: SceneTool, _ arguments: JSONValue, _ project: Project, _ host: Rows.PageHost) async -> String? {
        do { _ = try await call(tool, arguments, project, host); return nil } catch { return error.localizedDescription }
    }

    static func moment(_ word: String, _ seconds: Double, clip: String = "clip-two") -> JSONValue {
        .object(["clipId": .string(clip), "wordId": .string(word), "trackSeconds": .number(seconds)])
    }

    /// Where word `id` starts in clip-two as it plays: its source start on the clip's bed clock.
    static func clipSeconds(_ id: String, in project: Project) throws -> Double {
        let word = try #require(SceneTiming.words(of: project).first { $0.id == id })
        return try MusicBedClock.of(project: project, clipId: "clip-two").time(word.start)
    }

    @Test func theFactsAreTheTracksSummary() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try Self.project(), host = try Self.host()
            let answer = try await Self.call(.musicFacts, .object(["clipId": .string("clip-two")]), project, host)
            #expect(answer.project == nil)
            #expect(answer.result[ai: "facts"] == .string(try Self.facts().summary))
            #expect(answer.result[ai: "title"] == .string("Test track") && answer.result[ai: "trackId"] == .null)
            #expect(host.measured.withLock { $0 } == [Self.digest])
        }
    }

    /// Nothing is bought here: a clip without music hears where a track comes from, an id find_music didn't give is
    /// refused, and a file that can't be measured says so in the reader's words.
    @Test func onlyMusicTheProjectOrTheLibraryHas() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try Self.project(), host = try Self.host()
            #expect(await Self.refusal(.musicFacts, .object(["clipId": .string("clip-main")]), project, host)
                    == "Clip clip-main has no music. find_music finds a track; give its id as trackId.")
            #expect(await Self.refusal(.musicFacts, .object(["clipId": .string("clip-two"), "trackId": .string("free-0123")]), project, host)
                    == "trackId: find_music isn't available here; leave trackId out for the clip's own music.")
            host.music.withLock { $0 = [:] }
            #expect(await Self.refusal(.musicFacts, .object(["clipId": .string("clip-two")]), project, host)
                    == "The track cannot be read: no such file.")
        }
    }

    /// The moment lands on the word as it plays: the placer's bed, which puts trackSeconds on the word's start.
    @Test func aMomentOnAWordIsOneRowAndUndoGivesTheBytesFromBefore() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try Self.project(), host = try Self.host()
            let (session, _) = try Rows.session(project, host, [Rows.step("place_music_moment", Self.moment("w7", 10)), Rows.done])
            let before = try Rows.bytes(session.project)
            await Rows.send(session, "Put the music's strongest moment on 'saves'.")
            let turn = try Rows.turn(session)
            try #require(turn.changes.count == 1)
            let row = turn.changes[0]
            #expect(row.label == "Music: on \u{201C}saves\u{201D}" && row.clipId == "clip-two" && row.review == .applied)
            #expect(row.patch.allSatisfy { $0.path.hasPrefix("/music") }, "\(row.patch.map(\.path))")
            let entry = try #require(MusicProject.entry(for: "clip-two", in: session.project))
            let start = try Self.clipSeconds("w7", in: project)
            // The placer's own bed, landing included (a short dip before the word and a lift on it).
            let placed = MusicPlacer.place(MusicMomentRequest(trackSeconds: 10, clipSeconds: start), track: try #require(MusicProject.entry(for: "clip-two", in: project)),
                                           facts: try Self.facts(), project: project, clipId: "clip-two")
            #expect(placed.quality == .exact && entry == placed.entry, "\(entry)")
            #expect(abs(entry.startOffsetSeconds - (10 - start)) < 0.001, "\(entry)")
            #expect(try Rows.bytes(Rows.undo(session.project, turn.id, row.id)) == before)
        }
    }

    /// A refusal is the placer's own sentence: a moment in the track's silence, and one past the track's end.
    @Test func aRefusalIsInThePlacersOwnWords() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try Self.project(), host = try Self.host(), facts = try Self.facts()
            for seconds in [21.0, 31.0] {
                let request = MusicMomentRequest(trackSeconds: seconds, clipSeconds: try Self.clipSeconds("w7", in: project))
                let placer = MusicPlacer.place(request, track: try #require(MusicProject.entry(for: "clip-two", in: project)), facts: facts,
                                               project: project, clipId: "clip-two")
                #expect(placer.quality == .failed)
                #expect(await Self.refusal(.placeMusicMoment, Self.moment("w7", seconds), project, host) == placer.text)
            }
        }
    }

    /// The word must be heard in the clip: a cut word, or one of another clip, is refused before anything is measured.
    @Test func theWordMustBeHeardInTheClip() async throws {
        try await AgentScenes.$override.withValue(true) {
            var project = try Self.project()
            let host = try Self.host()
            #expect(await Self.refusal(.placeMusicMoment, Self.moment("w99", 10), project, host) == "wordId: no such word; read_transcript gives the ids.")
            #expect(await Self.refusal(.placeMusicMoment, Self.moment("w2", 10), project, host) == "wordId: w2 isn't heard in clip clip-two.")
            project.edits.cutWordIds += ["w7"]
            #expect(await Self.refusal(.placeMusicMoment, Self.moment("w7", 10), project, host) == "wordId: w7 isn't heard in clip clip-two.")
            #expect(host.measured.withLock { $0.isEmpty })
        }
    }

    /// What the placer says to ask first about waits for the creator, except where the music starts in the track, which is
    /// what was asked: here the clip's own longer fade in. The row needs them and says what it replaces.
    @Test func aMomentThatReplacesTheCreatorsMusicWaitsForThem() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try Self.project(fadeIn: 4), host = try Self.host()
            let (session, _) = try Rows.session(project, host, [Rows.step("place_music_moment", Self.moment("w7", 10)), Rows.done])
            await Rows.send(session, "Put the music's strongest moment on 'saves'.")
            let row = try #require(try Rows.turn(session).changes.first)
            #expect(row.review == .needsYou, "\(String(describing: row.review))")
            #expect(row.check == "It replaces the present fades.", "\(row.check ?? "no check")")
        }
    }
}
