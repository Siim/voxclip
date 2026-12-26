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
        // The file keeps the beat; no group draws it.
        #expect(project.scenes[0].beats.map(\.id) == ["intro", "chart"])
        let groups = try #require(SceneTiming.groups(project.scenes[0], shape: .portrait, beats: cut, fps: 30, frameCount: 210))
        #expect(groups.count == 1 && Self.entries(groups[0]).map { $0["id"] } == [.string("intro")])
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

    /// The beats of a one-beat scene over `words` (id, start, end) in a clip that keeps `kept` (source seconds, each end
    /// rounded to the sample grid as a plan rounds it) at `rate`.
    static func onGrid(rate: Double, kept: [Range<Double>], words: [(String, Double, Double)], beat: ProjectScene.Beat) -> [SceneBeatTime] {
        let samples = kept.map { MediaInterval(startSample: Int64(EditingPrimitives.jsRound($0.lowerBound * rate)),
                                               endSample: Int64(EditingPrimitives.jsRound($0.upperBound * rate))) }
        let plan = EditPlan(sampleRate: rate, totalSamples: Int64(4 * rate), kept: samples)
        let scene = ProjectScene(id: "scene", clipId: "clip", title: "Grid", asset: String(repeating: "a", count: 64), layers: [.front],
                                 beats: [beat], variants: [:])
        let timeline = RenderTimeline.legacy(plan)
        return SceneTiming.beats(scene, words: words.map { SceneTiming.Word(id: $0.0, start: $0.1, end: $0.2) }, timeline: timeline,
                                 speed: ClipSpeedTiming(speed: 1), duration: timeline.duration, fps: 30)
    }

    /// A word plays only where the clip plays a sample of it (second review, D). On a 44,100 Hz recording w1 ends and w2
    /// starts at 1.001 s, between two samples. A clip that starts at w2 keeps sample 44,144 (1.0009977 s): 2 µs of w1 in
    /// seconds, none on the grid. A beat on w1 alone, held 0.5 s past its end, must not show over w2.
    @Test func aTrimmedWordLeavesNoBeatOnTheNextWord() {
        let words = [("w1", 0.5, 1.001), ("w2", 1.001, 1.5), ("w3", 1.5, 2.0)]
        let onW1 = ProjectScene.Beat(id: "b", name: "b", firstWordId: "w1", lastWordId: "w1", endOffset: 0.5)
        #expect(Self.onGrid(rate: 44_100, kept: [1.001..<3], words: words, beat: onW1).isEmpty)
        // The word that does play keeps its beat, from the clip's first frame.
        let onW2 = ProjectScene.Beat(id: "b", name: "b", firstWordId: "w2", lastWordId: "w2")
        #expect(Self.onGrid(rate: 44_100, kept: [1.001..<3], words: words, beat: onW2).map(\.id) == ["b"])
    }

    /// The same at a trimmed end: the clip ends at w1, whose end 1.00102 s rounds up to sample 44,145, so 0.4 µs of w2 is
    /// inside in seconds. A beat on w2 alone, starting 0.5 s early, must not show over w1.
    @Test func aWordTrimmedAtTheEndLeavesNoBeat() {
        let words = [("w1", 0.5, 1.00102), ("w2", 1.00102, 1.5)]
        let onW2 = ProjectScene.Beat(id: "b", name: "b", firstWordId: "w2", lastWordId: "w2", startOffset: -0.5)
        #expect(Self.onGrid(rate: 44_100, kept: [0..<1.00102], words: words, beat: onW2).isEmpty)
    }

    /// And at a cut between touching words: w2 is cut on its own, its edges between samples (1.00102 s rounds up,
    /// 1.50001 s down), so slivers of it are kept on both sides in seconds and none on the grid.
    @Test func aWordCutBetweenTouchingWordsLeavesNoBeat() {
        let words = [("w1", 0.5, 1.00102), ("w2", 1.00102, 1.50001), ("w3", 1.50001, 2.0)]
        let onW2 = ProjectScene.Beat(id: "b", name: "b", firstWordId: "w2", lastWordId: "w2", startOffset: -0.3, endOffset: 0.3)
        #expect(Self.onGrid(rate: 44_100, kept: [0..<1.00102, 1.50001..<3], words: words, beat: onW2).isEmpty)
    }

    /// At 48,000 Hz the same times sit on the grid: nothing changes there.
    @Test func onA48kGridTheBeatsStayAsTheyWere() throws {
        let words = [("w1", 0.5, 1.001), ("w2", 1.001, 1.5), ("w3", 1.5, 2.0)]
        let onW1 = ProjectScene.Beat(id: "b", name: "b", firstWordId: "w1", lastWordId: "w1", endOffset: 0.5)
        #expect(Self.onGrid(rate: 48_000, kept: [1.001..<3], words: words, beat: onW1).isEmpty)
        let onW2 = ProjectScene.Beat(id: "b", name: "b", firstWordId: "w2", lastWordId: "w2", endOffset: 0.25)
        let beat = try #require(Self.onGrid(rate: 48_000, kept: [1.001..<3], words: words, beat: onW2).first)
        #expect(abs(beat.start) < 1e-9 && abs(beat.end - 0.749) < 1e-9, "\(beat)")
        #expect(Self.close(try Self.beats(Self.project()), [("intro", 0.3, 2.3), ("chart", 4.0, 6.5)]))
    }

    /// The pictures the masks are made for are the ones the compositor shows (second review, G): one revoiced 0–6 s piece
    /// played in 4 s with its video cut from 1 s to 3 s. Rendered 2.2–2.4 s (frames 66 to 71) shows source 4.2–4.4 s
    /// through the timeline's `sourceTime`, as the compositor finds it, not 3.3–3.6 s across the uncut piece.
    @Test func theMasksPicturesAreTheOnesTheCompositorShows() throws {
        let piece = VoiceLabOutputPiece(kind: .synth, sourceStartSample: 0, sourceEndSample: 288_000, outputStartSample: 0,
                                        outputEndSample: 192_000, segmentId: "s", assetId: "a", audio: nil)
        var plan = VoiceLabOutputPlan(sampleRate: 48_000, totalSourceSamples: 288_000, pieces: [piece], captions: [], scope: .full)
        plan.videoCuts["s"] = [VoiceLabVideoCut(startSample: 48_000, endSample: 144_000)]
        let timeline = RenderTimeline.voiceLab(plan)
        let root = URL(fileURLWithPath: "/data")
        let input = SceneRenderInput(sceneId: "scene", asset: String(repeating: "a", count: 64), folder: root, cache: root, layers: [.behind],
                                     shape: .portrait, beats: [SceneBeatTime(id: "b", start: 2.2, end: 2.4)],
                                     groups: [SceneGroup(frames: 66..<72, beats: [SceneBeatTime(id: "b", start: 0, end: 0.2)], data: Data("{}".utf8))],
                                     fps: 30, frameCount: 120, width: 1080, height: 1920, captions: .shown)
        let ranges = input.sourceRanges(timeline: timeline, speed: ClipSpeedTiming(speed: 1))
        #expect(ranges.count == 1 && abs((ranges.first?.lowerBound ?? 0) - 4.2) < 1e-6 && abs((ranges.first?.upperBound ?? 0) - 4.4) < 1e-6,
                "\(ranges)")
        for n in 66..<72 { #expect(ranges.contains { $0.contains(timeline.sourceTime(Double(n) / 30)) }, "frame \(n)") }
    }

    static func fields(_ group: SceneGroup) -> [String: JSONValue] {
        guard case .object(let fields) = try? JSONDecoder().decode(JSONValue.self, from: group.data) else { return [:] }
        return fields
    }
    static func entries(_ group: SceneGroup) -> [[String: JSONValue]] {
        guard case .array(let entries) = fields(group)["beats"] else { return [] }
        return entries.compactMap { if case .object(let e) = $0 { e } else { nil } }
    }

    /// Each group is a small scene of its own (look change 1): its beats only, on the picture grid, counted from the
    /// group's first frame, with all the data that isn't a beat.
    @Test func eachGroupGetsItsOwnBeatsFromItsOwnFrameZero() throws {
        let project = try Self.project()
        let beats = try Self.beats(project)
        let groups = try #require(SceneTiming.groups(project.scenes[0], shape: .portrait, beats: beats, fps: 30, frameCount: 225))
        // intro 0.3…2.3 s is frames 9…68, chart 4.0…6.5 s is frames 120…194.
        #expect(groups.map(\.frames) == [9..<69, 120..<195])
        #expect(groups.map { $0.beats.map(\.id) } == [["intro"], ["chart"]])
        #expect(groups[0].beats == [SceneBeatTime(id: "intro", start: 0, end: 60.0 / 30)])
        #expect(groups[1].beats == [SceneBeatTime(id: "chart", start: 0, end: 75.0 / 30)])
        let intro = Self.entries(groups[0]), chart = Self.entries(groups[1])
        #expect(intro.count == 1 && intro[0]["start"] == .number(0) && intro[0]["end"] == .number(2) && intro[0]["text"] == .string("WE MADE IT"))
        #expect(chart.count == 1 && chart[0]["start"] == .number(0) && chart[0]["end"] == .number(2.5))
        let colors = project.scenes[0].variants["9:16"].flatMap { if case .object(let v) = $0 { v["colors"] } else { nil } }
        #expect(groups.allSatisfy { Self.fields($0)["colors"] == colors })
        #expect(SceneTiming.groups(project.scenes[0], shape: .square, beats: beats, fps: 30, frameCount: 225) == nil, "no variant for 1:1")
        #expect(SceneTiming.frames(beats, fps: 30, frameCount: 225) == groups.map(\.frames))
        // Beats that touch or overlap are one group.
        let touching = [SceneBeatTime(id: "intro", start: 0.3, end: 2.3), SceneBeatTime(id: "chart", start: 2.3, end: 3)]
        let one = try #require(SceneTiming.groups(project.scenes[0], shape: .portrait, beats: touching, fps: 30, frameCount: 225))
        #expect(one.map(\.frames) == [9..<90] && one[0].beats == [SceneBeatTime(id: "intro", start: 0, end: 2), SceneBeatTime(id: "chart", start: 2, end: 2.7)])
    }

    /// Three separate beats (w2…w3, w7…w8, w12…w14). Nothing about a group's place in the clip is in its data: a cut before
    /// the first or between two leaves every group's data as it was; a cut inside the third changes only the third's. A
    /// changed text in one beat changes only its group. Two groups that swap places in a story keep their data.
    @Test func aGroupsDataIgnoresWhereItLands() throws {
        var project = try Self.project()
        project.scenes[0].beats = [
            .init(id: "intro", name: "a", firstWordId: "w2", lastWordId: "w3", startOffset: 0, endOffset: 0),
            .init(id: "chart", name: "b", firstWordId: "w7", lastWordId: "w8", startOffset: 0, endOffset: 0),
            .init(id: "third", name: "c", firstWordId: "w12", lastWordId: "w14", startOffset: 0, endOffset: 0),
        ]
        guard case .object(var variant) = project.scenes[0].variants["9:16"], case .array(var entries) = variant["beats"] else { Issue.record("variant"); return }
        entries.append(.object(["id": .string("third"), "text": .string("AND THEN")]))
        variant["beats"] = .array(entries)
        project.scenes[0].variants["9:16"] = .object(variant)
        // The groups a 9:16 render gets, the clip's own length included (a story's join makes it longer).
        func groups(_ project: Project) throws -> [SceneGroup] {
            let timeline = try RenderCallerInputs.timeline(project: project, clipID: "clip-main")
            return try #require(SceneRenderInput.resolve(project: project, clipID: "clip-main", timeline: timeline, speed: ClipSpeedTiming(speed: 1),
                                                         output: OutputSpec(size: PixelSize(width: 1080, height: 1920), fps: 30, videoBitrate: 1),
                                                         dataRoot: URL(fileURLWithPath: "/data"))).groups
        }
        func datas(_ project: Project) throws -> [Data] { try groups(project).map(\.data) }
        let base = try datas(project)
        #expect(base.count == 3)
        for (cut, same) in [(["w1"], [true, true, true]), (["w5"], [true, true, true]), (["w13"], [true, true, false])] {
            var edited = project
            edited.edits.cutWordIds = cut
            let after = try datas(edited)
            #expect(after.count == 3 && zip(base, after).map { $0 == $1 } == same, "cut \(cut)")
        }
        var retold = project
        guard case .object(var v) = retold.scenes[0].variants["9:16"], case .array(var e) = v["beats"], case .object(var chart) = e[1] else { return }
        chart["values"] = .array([.number(1), .number(2)])
        e[1] = .object(chart); v["beats"] = .array(e); retold.scenes[0].variants["9:16"] = .object(v)
        #expect(zip(base, try datas(retold)).map { $0 == $1 } == [true, false, true])
        // A story told the other way round: its second part (w9…w15) first, then w1…w8.
        var story = project
        story.edits.clips[0].parts = [ClipPart(id: "back", startWordId: "w9", endWordId: "w15"), ClipPart(id: "front", startWordId: "w1", endWordId: "w8")]
        let swapped = try datas(story)
        let told = try groups(story).map { ($0.frames, $0.beats.map(\.id)) }
        #expect(Set(swapped) == Set(base) && swapped != base, "the same groups in another order: \(told)")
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
