import Foundation
import Testing
@testable import VoxClipCore

/// A clip's scene through edits (scene plan 4b, step 5): it goes wherever its clip goes, and a project never holds a scene
/// for a clip it doesn't have, because such a file would not open again.
@Suite(.offlineFixtures) struct SceneEditTests {
    /// The v11 golden project: a scene on `clip-main` (beats w2…w4 and w9…w12, variants 9:16 and 16:9).
    static func golden() throws -> Project { try JSONProjectStore.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip")) }

    @Test func aNewTranscriptTakesTheScenesWithTheClips() throws {
        var project = try Self.golden()
        #expect(!project.scenes.isEmpty)
        project.replaceTranscript(try #require(project.transcript))
        #expect(project.edits.clips.isEmpty && project.scenes.isEmpty, "the scenes named the old words and clips")
        // And the file opens again.
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(project)).scenes.isEmpty)
    }

    @Test func aSceneWhoseClipIsGoneIsDroppedWhenSavedAndOpened() throws {
        var project = try Self.golden()
        // A clip removed by a path that knows about everything a clip owns but its scene.
        project.edits.clips.removeAll { $0.id == "clip-main" }
        project.clipEffects.removeAll { $0.clipId == "clip-main" }
        project.clipControls.removeAll { $0.clipId == "clip-main" }
        project.music.removeAll { $0.clipId == "clip-main" }
        project.motionCues.removeAll { $0.clipID == "clip-main" }
        if project.edits.activeClipId == "clip-main" { project.edits.activeClipId = nil }
        let cleaned = JSONProjectStore.cleanReferences(project)
        #expect(cleaned.project.scenes.isEmpty)
        #expect(cleaned.warnings.contains("Dropped 1 invalid scene reference(s)"), "\(cleaned.warnings)")
        let saved = try JSONProjectStore.encode(project)
        #expect(try JSONProjectStore.decode(saved).scenes.isEmpty, "saved without it, so it opens again")
    }

    /// Adding, replacing, changing data, switching off and removing are each one change with its own Undo name; going
    /// back is the project before, and a change that changes nothing is no change.
    @Test func eachSceneEditIsOneChange() throws {
        let golden = try Self.golden()
        let scene = try #require(golden.scenes.first)
        func apply(_ edit: SceneEdit, _ project: Project) throws -> (project: Project, undoName: String) { try ProjectScenes.apply(edit, to: project) }
        // One word of the page's own text.
        guard case .object(var portrait) = try #require(scene.variant(for: .portrait)), case .array(var beats) = try #require(portrait["beats"]),
              case .object(var intro) = beats[0] else { Issue.record("the golden variant changed"); return }
        intro["text"] = .string("WE DID IT")
        beats[0] = .object(intro)
        portrait["beats"] = .array(beats)
        let word = try apply(.setVariant(clipId: "clip-main", shape: .portrait, data: .object(portrait)), golden)
        #expect(word.undoName == "Change graphics")
        var expected = golden
        expected.scenes[0].variants["9:16"] = .object(portrait)
        #expect(word.project == expected, "only the variant changed")
        let off = try apply(.setEnabled(clipId: "clip-main", enabled: false), golden)
        #expect(off.undoName == "Turn graphics off" && off.project.scenes[0].enabled == false)
        #expect(try apply(.setEnabled(clipId: "clip-main", enabled: true), golden).project == golden, "no change")
        let removed = try apply(.remove(clipId: "clip-main"), golden)
        #expect(removed.undoName == "Remove graphics" && removed.project.scenes.isEmpty)
        let added = try apply(.add(scene), removed.project)
        #expect(added.undoName == "Add graphics" && added.project == golden)
        var other = scene
        other.title = "Another page"
        other.variants.removeValue(forKey: "16:9")
        let replaced = try apply(.replace(other), golden)
        #expect(replaced.undoName == "Replace graphics" && replaced.project.scenes == [other])
        #expect(try apply(.setVariant(clipId: "clip-main", shape: .landscape, data: nil), golden).project.scenes[0].shapes == [.portrait])
        // The second clip can have one too, and the file keeps both.
        var second = scene
        second.id = "scene-2"; second.clipId = "clip-two"
        second.beats = [ProjectScene.Beat(id: "intro", name: "Again", firstWordId: "w5", lastWordId: "w6")]
        // Its data has its one beat (review 4b, 10).
        second.variants = ["9:16": .object(["beats": .array([.object(["id": .string("intro"), "text": .string("AGAIN")])])])]
        let both = try apply(.add(second), golden).project
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(both)).scenes == [scene, second])
    }

    /// The timeline gets one item per beat, on the titles' lane, from its words; it follows them and can't be dragged.
    @Test func eachBeatIsATimelineItemThatFollowsItsWords() throws {
        var project = try Self.golden()
        func items(_ project: Project) throws -> [TimelineItem] {
            let plan = try RenderCallerInputs.editPlan(project: project, clipID: "clip-main")
            return TimelineItems.layout(project: project, plan: plan, scope: "clip-main", axis: .edited).items.filter { if case .scene = $0.id { true } else { false } }
        }
        let beats = try items(project)
        #expect(beats.map(\.id) == [.scene("intro"), .scene("chart")] && beats.allSatisfy { $0.lane == .titles && $0.kind == "scene" })
        // intro: w2 (0.5 s) - 0.2 to w4's end (2.0 s) + 0.3; chart: w9 (4.0 s) to w12's end (6.0 s) + 0.5.
        let spans = beats.map { $0.editedIntervals.map { [$0.start, $0.end] } }
        #expect(spans == [[[0.3, 2.3]], [[4.0, 6.5]]], "\(spans)")
        // A cut before the chart moves it with its words.
        project.edits.cutWordIds = ["w6"]
        let moved = try items(project)
        #expect(moved.last?.editedIntervals.map { [$0.start, $0.end] } == [[3.5, 6.0]], "\(moved.map(\.editedIntervals))")
        let twoPlan = try RenderCallerInputs.editPlan(project: project, clipID: "clip-two")
        #expect(!TimelineItems.layout(project: project, plan: twoPlan, scope: "clip-two", axis: .edited).items.contains { if case .scene = $0.id { true } else { false } },
                "the other clip has no beats")
        let plan = try RenderCallerInputs.editPlan(project: project, clipID: "clip-main")
        guard case .failure(let refusal) = TimelineEdits.apply(.move(items: [.scene("chart")], toAnchor: 1), project: project, plan: plan, scope: "clip-main") else {
            Issue.record("a beat moved by hand"); return
        }
        #expect(refusal.copy == "These graphics follow their words: cut or restore the words to move them.")
        var off = project
        off.scenes[0].enabled = false
        #expect(try items(off).isEmpty, "switched off: no items")
    }

    /// Split and Split All pass over graphics (review 4b, 16): a beat under the playhead is left alone and follows its words,
    /// while the title beside it and the speech are split; only a beat chosen by itself says why it can't be split.
    @Test func splitPassesOverGraphics() throws {
        var project = try Self.golden()
        project.clipEffects = [ClipEffect(id: "title", clipId: "clip-main", kind: .title, start: 0.5, end: 2, text: "Opening", position: .top)]
        let plan = try RenderCallerInputs.editPlan(project: project, clipID: "clip-main")
        func apply(_ edit: TimelineEdit) -> Result<(project: Project, undoName: String), TimelineEditRefusal> {
            TimelineEdits.apply(edit, project: project, plan: plan, scope: "clip-main")
        }
        // 1.0 s is inside the intro beat (0.3–2.3 s) and the title.
        switch apply(.split(items: [], atSource: 1)) {
        case .success(let split):
            #expect(split.project.clipEffects.map { [$0.start, $0.end] } == [[0.5, 1], [1, 2]])
            #expect(split.project.scenes == project.scenes)
        case .failure(let refusal): Issue.record("Split: \(refusal.copy)")
        }
        switch apply(.splitAll(atSource: 1)) {
        case .success(let split):
            // The clip becomes two parts; its scene stays as it is and its beats follow their words.
            #expect(split.project.edits.clips.first { $0.id == "clip-main" }?.playParts.count == 2)
            #expect(split.project.scenes == project.scenes)
        case .failure(let refusal): Issue.record("Split All: \(refusal.copy)")
        }
        guard case .failure(let refusal) = apply(.split(items: [.scene("intro")], atSource: 1)) else {
            Issue.record("a chosen beat was split"); return
        }
        #expect(refusal.copy == "These graphics follow their words: cut or restore the words to move them.")
    }

    /// A beat is its words (review 4b, 9): words that are cut don't count, even when a cut edge keeps 80 ms of the first;
    /// and the timeline shows the beat the render draws, in its rendered seconds brought back to the editor's clock, so at
    /// 2× the chart's half second after its words is a second on the timeline.
    @Test func aBeatIsItsSurvivingWords() throws {
        var project = try Self.golden()
        func items(_ project: Project) throws -> [TimelineItem] {
            let plan = try RenderCallerInputs.editPlan(project: project, clipID: "clip-main")
            return TimelineItems.layout(project: project, plan: plan, scope: "clip-main", axis: .edited).items.filter { if case .scene = $0.id { true } else { false } }
        }
        func rendered(_ project: Project) throws -> [String] {
            let request = RenderRequest(sourceURL: URL(fileURLWithPath: "/synthetic/DJI_0007.MOV"), plan: try RenderCallerInputs.editPlan(project: project, clipID: "clip-main"),
                                        output: OutputSpec(size: PixelSize(width: 1080, height: 1920), fps: 30, videoBitrate: 1))
            return try RenderCallerInputs.prepare(request, project: project, clipID: "clip-main", dataRoot: URL(fileURLWithPath: "/data")).scene?.beats.map(\.id) ?? []
        }
        project.edits.cutWordIds = ["w9", "w10", "w11", "w12"]
        project.edits.cutEdges = ["w9": 4.08]
        #expect(try rendered(project) == ["intro"], "the chart's words are all cut")
        #expect(try items(project).map(\.id) == [.scene("intro")])
        var fast = try Self.golden()
        fast.clipControls = [ProjectClipControls(clipId: "clip-main", speed: 2)]
        let spans = try items(fast).map { $0.editedIntervals.map { [$0.start, $0.end] } }
        // intro: 0.5 - 0.4 (0.2 rendered) to 2.0 + 0.6 (0.3 rendered); chart: 4.0 to 6.0 + 1.0 (0.5 rendered).
        #expect(spans == [[[0.1, 2.6]], [[4.0, 7.0]]], "\(spans)")
    }

    /// Each shape's data with `beats` has one entry per beat of the scene, by id (review 4b, 10): an edit is refused with
    /// the shape and the id; a file that has such data plays without the scene and says why. A second recording's word
    /// is a valid anchor.
    @Test func aShapesBeatsAreTheScenesBeats() throws {
        let golden = try Self.golden()
        func refusal(_ data: [[String: String]]) -> String? {
            let value = JSONValue.object(["beats": .array(data.map { .object($0.mapValues(JSONValue.string)) })])
            do { _ = try ProjectScenes.apply(.setVariant(clipId: "clip-main", shape: .portrait, data: value), to: golden); return nil }
            catch let refusal as SceneEditRefusal { return refusal.copy } catch { return "\(error)" }
        }
        #expect(refusal([["id": "intro"], ["id": "chart"]]) == nil)
        #expect(refusal([["id": "intro"]]) == "The 9:16 data has no beat \u{201C}chart\u{201D}.")
        #expect(refusal([["id": "intro"], ["id": "chart"], ["id": "month"]]) == "The 9:16 data has a beat \u{201C}month\u{201D} these graphics don't have.")
        #expect(refusal([["id": "intro"], ["id": "intro"], ["id": "chart"]]) == "The 9:16 data has the beat \u{201C}intro\u{201D} twice.")
        var scene = try #require(golden.scenes.first)
        scene.variants["16:9"] = .object(["beats": .array([.object(["id": .string("intro")])])])
        #expect(throws: SceneEditRefusal("The 16:9 data has no beat \u{201C}chart\u{201D}.")) { try ProjectScenes.apply(.replace(scene), to: golden) }
        // An older file with such data opens; the render leaves the scene out and says why.
        var old = golden
        old.scenes[0].variants["9:16"] = .object(["beats": .array([.object(["id": .string("intro")])])])
        let request = RenderRequest(sourceURL: URL(fileURLWithPath: "/synthetic/DJI_0007.MOV"), plan: try RenderCallerInputs.editPlan(project: old, clipID: "clip-main"),
                                    output: OutputSpec(size: PixelSize(width: 1080, height: 1920), fps: 30, videoBitrate: 1))
        let input = try RenderCallerInputs.prepare(request, project: old, clipID: "clip-main", dataRoot: URL(fileURLWithPath: "/data")).scene
        #expect(input?.problem == "The 9:16 data has no beat \u{201C}chart\u{201D}.")
        #expect(try JSONProjectStore.decode(JSONProjectStore.encode(old)).scenes == old.scenes, "the file still opens")
        // Two recordings: the second one's words, prefixed, are anchors too.
        let two = try JSONProjectStore.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
        let second = ProjectScene(id: "scene-two", clipId: "clip-main", title: "Second take", asset: String(repeating: "a", count: 64),
                                  layers: [.front], captions: .shown,
                                  beats: [ProjectScene.Beat(id: "b", name: "Report", firstWordId: "r2.w1", lastWordId: "r2.w2", startOffset: 0, endOffset: 0)],
                                  variants: ["9:16": .object([:])])
        #expect(try ProjectScenes.apply(.add(second), to: two).project.scenes == [second])
    }

    @Test func aSceneEditThatCantBeMadeSaysWhy() throws {
        let golden = try Self.golden()
        let scene = try #require(golden.scenes.first)
        func refusal(_ edit: SceneEdit) -> String? {
            do { _ = try ProjectScenes.apply(edit, to: golden); return nil } catch let refusal as SceneEditRefusal { return refusal.copy } catch { return "\(error)" }
        }
        #expect(refusal(.add(scene)) == "This clip has graphics already.")
        #expect(refusal(.remove(clipId: "clip-two")) == "This clip has no graphics.")
        var nowhere = scene
        nowhere.clipId = "clip-gone"
        #expect(refusal(.add(nowhere)) == "There is no such clip.")
        var unknown = scene
        unknown.clipId = "clip-two"
        unknown.beats[0].lastWordId = "w99"
        #expect(refusal(.add(unknown)) == "The beat \u{201C}The opening line\u{201D} names a word this project doesn't have.")
        var twin = scene
        twin.clipId = "clip-two"
        #expect(refusal(.add(twin)) == "These graphics can't be kept in the project: scenes/1: duplicate scene id.")
        let heavy = JSONValue.object(["text": .string(String(repeating: "x", count: ProjectScenes.maximumVariantWeight))])
        #expect(refusal(.setVariant(clipId: "clip-main", shape: .square, data: heavy))?.hasPrefix("These graphics can't be kept in the project: scenes/0/variants/1:1") == true,
                "\(String(describing: refusal(.setVariant(clipId: "clip-main", shape: .square, data: heavy))))")
    }

    /// FCPXML and subtitles leave a clip's graphics out and say so; the export check gets a line of its own for graphics
    /// that can't be drawn, even with no captions to check (decision 10).
    @Test func whatLeavesTheGraphicsOutSaysSo() throws {
        let golden = try Self.golden()
        #expect(ProjectScenes.leftOut(golden, clipIDs: ["clip-main"]) == ProjectScenes.leftOutNotice)
        #expect(ProjectScenes.leftOut(golden, clipIDs: ["clip-two", nil]) == nil, "another clip, the full take")
        let off = try ProjectScenes.apply(.setEnabled(clipId: "clip-main", enabled: false), to: golden).project
        #expect(ProjectScenes.leftOut(off, clipIDs: ["clip-main"]) == nil, "switched off")

        var input = ExportCheckInput(expected: [], heard: nil, video: nil, audio: nil, frameSeconds: 1.0 / 30, loudness: nil, frame: .init(width: 1080, height: 1920))
        #expect(ExportCheck.run(input)[.captions]?.status == .skipped)
        input.graphics = "The scene's files are not on this Mac."
        let result = try #require(ExportCheck.run(input)[.captions])
        #expect(result.status == .warning && result.reason == nil)
        #expect(result.items == [ExportCheckItem(kind: .graphics, time: 0, reason: "The scene's files are not on this Mac.")])
    }
}
