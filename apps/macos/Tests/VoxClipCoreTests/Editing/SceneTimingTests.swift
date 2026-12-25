import Foundation
import Testing
@testable import VoxClipCore

/// Times follow words (scene plan 4b, decision 6), through the clip's own timeline: the v11 golden project's clip plays
/// w1…w15, 0.5 s each with no pause; the scene's beats are w2…w4 (−0.2 s, +0.3 s) and w9…w12 (0, +0.5 s).
@Suite(.offlineFixtures) struct SceneTimingTests {
    static func project() throws -> Project { try ProjectJSON.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip")) }

    static func beats(_ project: Project, fps: Double = 30) throws -> [SceneBeatTime] {
        let scene = try #require(project.scenes.first)
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: scene.clipId)
        let speed = ClipSpeedTiming(speed: project.clipControls.first { $0.clipId == scene.clipId }?.speed ?? 1)
        return SceneTiming.beats(scene, words: SceneTiming.words(of: project), timeline: timeline, speed: speed,
                                 duration: speed.rendered(timeline.duration), fps: fps)
    }

    static func close(_ beats: [SceneBeatTime], _ expected: [(String, Double, Double)]) -> Bool {
        beats.count == expected.count && zip(beats, expected).allSatisfy { $0.id == $1.0 && abs($0.start - $1.1) < 1e-6 && abs($0.end - $1.2) < 1e-6 }
    }

    @Test func beatsSitOnTheirWords() throws {
        let beats = try Self.beats(Self.project())
        #expect(Self.close(beats, [("intro", 0.3, 2.3), ("chart", 4.0, 6.5)]), "\(beats)")
    }

    @Test func aCutBeforeABeatMovesIt() throws {
        var project = try Self.project()
        project.edits.cutWordIds = ["w1"]
        // intro's start moves before the clip's start and is held at 0.
        let beats = try Self.beats(project)
        #expect(Self.close(beats, [("intro", 0, 1.8), ("chart", 3.5, 6.0)]), "\(beats)")
    }

    @Test func aCutInsideABeatShortensIt() throws {
        var project = try Self.project()
        project.edits.cutWordIds = ["w10"]
        let beats = try Self.beats(project)
        #expect(Self.close(beats, [("intro", 0.3, 2.3), ("chart", 4.0, 6.0)]), "\(beats)")
    }

    @Test func aBeatWhoseWordsAreAllCutIsGoneAndComesBackWithThem() throws {
        let original = try Self.project()
        var project = original
        project.edits.cutWordIds = ["w9", "w10", "w11", "w12"]
        let cut = try Self.beats(project)
        #expect(cut.map(\.id) == ["intro"])
        // The file keeps the beat; the data the page gets leaves it out.
        #expect(project.scenes[0].beats.map(\.id) == ["intro", "chart"])
        let data = try #require(SceneTiming.data(project.scenes[0], shape: .portrait, beats: cut))
        guard case .object(let fields) = data, case .array(let entries) = fields["beats"] else { Issue.record("no beats"); return }
        #expect(entries.count == 1)
        // Undo: the same project again, the same beats again.
        #expect(try Self.beats(original) == Self.beats(original))
        #expect(Self.close(try Self.beats(original), [("intro", 0.3, 2.3), ("chart", 4.0, 6.5)]))
    }

    @Test func speedChangesAreIncluded() throws {
        var project = try Self.project()
        var controls = ProjectClipControls(clipId: "clip-main")
        controls.speed = 2
        project.clipControls = [controls]
        let beats = try Self.beats(project)
        // Words at half their times; the offsets are rendered seconds and stay as they are.
        #expect(Self.close(beats, [("intro", 0.25 - 0.2, 1.0 + 0.3), ("chart", 2.0, 3.0 + 0.5)]), "\(beats)")
    }

    @Test func thePageGetsSecondsAndNothingElseChanges() throws {
        let project = try Self.project()
        let beats = try Self.beats(project)
        let data = try #require(SceneTiming.data(project.scenes[0], shape: .portrait, beats: beats))
        guard case .object(let fields) = data, case .array(let entries) = fields["beats"],
              case .object(let intro) = entries[0], case .object(let chart) = entries[1] else { Issue.record("shape"); return }
        #expect(intro["start"] == .number(0.3) && intro["end"] == .number(2.3) && intro["text"] == .string("WE MADE IT"))
        #expect(chart["start"] == .number(4) && chart["end"] == .number(6.5))
        #expect(fields["colors"] == project.scenes[0].variants["9:16"].flatMap { if case .object(let v) = $0 { v["colors"] } else { nil } })
        #expect(SceneTiming.data(project.scenes[0], shape: .square, beats: beats) == nil, "no variant for 1:1")
        // The same data gives the same bytes.
        #expect(try SceneTiming.encoded(data) == SceneTiming.encoded(SceneTiming.data(project.scenes[0], shape: .portrait, beats: beats)!))
    }

    /// Only frames inside a beat are drawn: frame n shows n/fps, inside when start ≤ t < end.
    @Test func framesInsideBeats() {
        let beats = [SceneBeatTime(id: "a", start: 0.3, end: 2.3), SceneBeatTime(id: "b", start: 2.0, end: 2.5), SceneBeatTime(id: "c", start: 4, end: 6.5)]
        #expect(SceneTiming.frames(beats, fps: 30, frameCount: 300) == [9..<75, 120..<195])
        #expect(SceneTiming.frames(beats, fps: 30, frameCount: 150) == [9..<75, 120..<150])
        #expect(SceneTiming.frames([SceneBeatTime(id: "x", start: 1, end: 1.0001)], fps: 30, frameCount: 100) == [30..<31])
        #expect(SceneTiming.frames([], fps: 30, frameCount: 100).isEmpty)
    }
}
