import CryptoKit
import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Scene plan package 5, step 2: write_scene, edit_scene and read_scene on the project, with a stand-in for the host that
/// checks and stores pages (the real one runs in the scene lane: SceneToolHostTests).
@Suite(.offlineFixtures) struct SceneToolCallTests {
    /// A host that keeps folders in memory, says yes unless told no, and remembers every draft.
    final class Host: Sendable {
        let folders = Mutex<[String: [String: Data]]>([:])
        let drafts = Mutex<[SceneDraft]>([])
        let refusal: String?
        let report: String
        let choices: [ScenePictureChoice]
        let person: [ScenePersonNote]?

        init(refusal: String? = nil, report: String = "9:16: Passes.",
             choices: [ScenePictureChoice] = [.init(id: "own-picture-1", kind: .own, width: 800, height: 600)],
             folders: [String: [String: Data]] = [:], person: [ScenePersonNote]? = nil) {
            self.refusal = refusal; self.report = report; self.choices = choices; self.person = person
            self.folders.withLock { $0 = folders }
        }

        var host: HarnessSceneHost {
            HarnessSceneHost(files: { [self] digest in
                guard let files = folders.withLock({ $0[digest] }) else { throw HarnessError.invalid("No folder \(digest).") }
                return files
            }, pictures: { [choices] _, _ in choices }, make: { [self] draft, _ in
                drafts.withLock { $0.append(draft) }
                if let refusal { return .refused(report: refusal) }
                var files = draft.base.flatMap { base in folders.withLock { $0[base] } } ?? [:]
                for (name, text) in draft.files { files[name] = Data(text.utf8) }
                let digest = SHA256.hash(data: Data(files.keys.sorted().map { $0 + String(decoding: files[$0]!, as: UTF8.self) }.joined().utf8))
                    .map { String(format: "%02x", $0) }.joined()
                folders.withLock { $0[digest] = files }
                return .made(digest: digest, report: report)
            }, person: person.map { notes in { @Sendable _, _ in notes } })
        }
    }

    static func project() throws -> Project { try ProjectJSON.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip")) }

    static let page: JSONValue = .object([
        "clipId": .string("clip-two"), "title": .string("Hours saved"),
        "files": .array([.object(["name": .string("index.html"), "text": .string("<div data-layer=\"front\" id=\"word\"></div><script src=\"scene.js\"></script>")]),
                         .object(["name": .string("scene.js"), "text": .string("window.scene = {};")])]),
        "pictures": .array([.object(["id": .string("own-picture-1"), "name": .string("pictures/desk.png")])]),
        "fonts": .array([.object(["family": .string("Anton"), "weight": .number(400), "name": .string("fonts/Anton.ttf")])]),
        "layers": .array([.string("behind"), .string("front")]), "captions": .string("hidden"),
        "beats": .array([.object(["id": .string("hours"), "name": .string("Hours saved"), "firstWordId": .string("w7"), "lastWordId": .string("w8"),
                                  "endOffset": .number(0.4)])]),
        "data": .object(["9:16": .object(["beats": .array([.object(["id": .string("hours"), "text": .string("HOURS"), "rect": .array([60, 700, 960, 300].map { .number($0) })])])])]),
    ])

    static func page(_ change: (inout [String: JSONValue]) -> Void) -> JSONValue {
        guard case .object(var fields) = page else { return page }
        change(&fields)
        return .object(fields)
    }

    static func call(_ tool: SceneTool, _ arguments: JSONValue, _ project: Project, _ host: Host) async throws -> SceneTools.Answer {
        try await SceneTools.call(tool, arguments: arguments, project: project, shared: SharedResources.locate(), host: host.host)
    }

    static func refusal(_ tool: SceneTool, _ arguments: JSONValue, _ project: Project, _ host: Host = Host()) async -> String? {
        do { _ = try await call(tool, arguments, project, host); return nil }
        catch { return (error as? LocalizedError)?.errorDescription }
    }

    /// Decision 2: a page that passes becomes the clip's scene, its folder the host's, its data and beats the project's.
    @Test func aWrittenPageBecomesTheClipsScene() async throws {
        let host = Host(), project = try Self.project()
        let answer = try await Self.call(.writeScene, Self.page, project, host)
        let scene = try #require(answer.project?.scenes.first { $0.clipId == "clip-two" })
        let draft = try #require(host.drafts.withLock { $0.first })
        #expect(draft.base == nil && draft.check == .everything)
        #expect(draft.files.keys.sorted() == ["index.html", "scene.js"])
        #expect(draft.pictures == [.init(id: "own-picture-1", name: "pictures/desk.png")])
        #expect(draft.fonts == [.init(file: "anton/Anton-Regular.ttf", name: "fonts/Anton.ttf")])
        #expect(scene.id == "scene-2" && scene.title == "Hours saved" && scene.captions == .hidden && scene.layers == [.behind, .front])
        #expect(scene.beats == [.init(id: "hours", name: "Hours saved", firstWordId: "w7", lastWordId: "w8", startOffset: 0, endOffset: 0.4)])
        #expect(scene.variants == Self.page[ai: "data"].aiObject)
        #expect(host.folders.withLock { $0[scene.asset] } != nil)
        #expect(answer.result[ai: "label"] == .string("Graphics: 1 moment"))
        #expect(answer.result[ai: "check"] == .string("9:16: Passes."))
        #expect(answer.project?.scenes.first { $0.clipId == "clip-main" } == project.scenes.first, "the other clip's scene stays")
    }

    /// The lead's point 1 of step 3: a page with no data for the shape the clip renders at doesn't show, and the answer says so.
    @Test func theAnswerSaysWhenThePageDoesntShow() async throws {
        var project = try Self.project()
        #expect(try await Self.call(.writeScene, Self.page, project, Host()).result[ai: "check"] == .string("9:16: Passes."))
        project.export.aspect = .source
        #expect(try await Self.call(.writeScene, Self.page, project, Host()).result[ai: "check"]
            == .string("9:16: Passes.\nThe clip renders at 16:9; this page has data for 9:16 only, so it doesn't show."))
        project.export.aspect = .portrait
        project.clipControls = [ProjectClipControls(clipId: "clip-two", shape: .square)]
        #expect(try await Self.call(.writeScene, Self.page, project, Host()).result[ai: "check"]
            == .string("9:16: Passes.\nThe clip renders at 1:1; this page has data for 9:16 only, so it doesn't show."))
    }

    /// The lead's point 3 of step 3: whenever the answer quotes the page, the fixed notice comes first.
    @Test func quotedPageTextComesAfterTheNotice() async throws {
        let warning = "9:16: Passes. Warning: The text \u{201C}HOURS\u{201D} is drawn 14 px high."
        #expect(try await Self.call(.writeScene, Self.page, try Self.project(), Host(report: warning)).result[ai: "check"]
            == .string(SceneTools.pageNotice + "\n" + warning))
        #expect(try await Self.call(.writeScene, Self.page, try Self.project(), Host()).result[ai: "check"] == .string("9:16: Passes."))
    }

    /// The lead's step 4: VoxClip sees where the person is and the checker can't. After a page passes, the answer says what
    /// the person hides and what covers the face, and gives the face and the free areas; read_scene gives them before a
    /// first page too.
    @Test func theAnswerSaysWhereThePersonIs() async throws {
        let page = PixelSize(width: 1080, height: 1920)
        let notes = [ScenePersonNote(beat: "hours", name: "Hours saved", seconds: 2.5, page: page, face: [300, 400, 480, 560],
                                     beside: [[40, 40, 1000, 300]], over: [[0, 1220, 1080, 180], [0, 240, 170, 960]], hidden: 0.91, overFace: 0.4, overForehead: nil),
                     ScenePersonNote(beat: "chart", name: nil, seconds: 4, page: page, face: nil, beside: [], over: [], hidden: 0.2, overFace: nil, overForehead: 0.5)]
        let host = Host(person: notes), project = try Self.project()
        let answer = try await Self.call(.writeScene, Self.page, project, host)
        let check = answer.result[ai: "check"].aiString ?? ""
        #expect(check.hasPrefix(SceneTools.pageNotice + "\n9:16: Passes.\n"))
        #expect(check.contains("Beat \u{201C}Hours saved\u{201D}: the person hides 91% of the words behind them. In a close shot put them in front, in an over area."))
        #expect(check.contains("Beat \u{201C}Hours saved\u{201D}: the graphics in front cover 40% of the eyes and mouth. Move them into a beside or over area."))
        #expect(check.contains("Beat \u{201C}chart\u{201D}: the graphics in front cover the forehead. Above or beside the head reads better."))
        #expect(!check.contains("hides 20%"), "what the person hides under 60 % is no note")
        #expect(answer.result[ai: "person"].aiArray.first == .object([
            "beat": .string("hours"), "seconds": .number(2.5), "page": .array([.number(1080), .number(1920)]),
            "face": .array([300, 400, 480, 560].map { .number($0) }),
            "beside": .array([[40.0, 40, 1000, 300]].map { .array($0.map { .number($0) }) }),
            "over": .array([[0.0, 1220, 1080, 180], [0, 240, 170, 960]].map { .array($0.map { .number($0) }) }),
            // Lead, after step 6: what hiding the captions gains; a host that measures no captions gives the same areas.
            "overCaptionsHidden": .array([[0.0, 1220, 1080, 180], [0, 240, 170, 960]].map { .array($0.map { .number($0) }) }),
            "hiddenBehind": .number(0.91)]))
        let before = try await Self.call(.readScene, .object(["clipId": .string("clip-two")]), project, host)
        #expect(before.result[ai: "scene"] == .null && before.result[ai: "person"].aiArray.count == 2)
    }

    /// Decision 2: with errors nothing is proposed, and the answer is the checker's report.
    @Test func aRefusedPageChangesNothing() async throws {
        let report = "Nothing was proposed: the page has problems at 9:16.\nFix this first: frame 3 changed after seek(3)."
        #expect(await Self.refusal(.writeScene, Self.page, try Self.project(), Host(refusal: report)) == report)
    }

    /// The page reaches nothing new: a clip, word, picture or font the project and the app don't have is refused before
    /// anything is made, and a picture comes only from the clip's own list (never another project's).
    @Test func theProjectRulesRefuseBeforeAnythingIsMade() async throws {
        let project = try Self.project()
        func beat(_ fields: [String: JSONValue]) -> JSONValue {
            Self.page { $0["beats"] = .array([.object(["id": .string("hours"), "name": .string("Hours")].merging(fields) { a, _ in a })]) }
        }
        let cases: [(JSONValue, String)] = [
            (Self.page { $0["clipId"] = .string("clip-nine") }, "clipId: no such clip; read_clips lists them."),
            (beat(["firstWordId": .string("w99"), "lastWordId": .string("w8")]), "beats/0/firstWordId: no such word; read_transcript gives the ids."),
            (beat(["firstWordId": .string("w8"), "lastWordId": .string("w7")]), "beats/0: lastWordId comes before firstWordId."),
            (beat(["firstWordId": .string("w1"), "lastWordId": .string("w3")]), "beats/0: none of its words plays in clip clip-two."),
            (Self.page { $0["pictures"] = .array([.object(["id": .string("their-picture"), "name": .string("a.png")])]) },
             "pictures/0/id: no such picture for this clip; read_scene lists them."),
            (Self.page { $0["fonts"] = .array([.object(["family": .string("Comic"), "weight": .number(400), "name": .string("c.ttf")])]) },
             "fonts/0: no bundled font of that family and weight."),
            (Self.page { $0["fonts"] = .array([.object(["family": .string("Anton"), "weight": .number(400), "name": .string("c.otf")])]) },
             "fonts/0/name: the bundled file is .ttf."),
        ]
        for (arguments, refusal) in cases {
            let host = Host()
            #expect(await Self.refusal(.writeScene, arguments, project, host) == refusal)
            #expect(host.drafts.withLock { $0.isEmpty }, "\(refusal): nothing was made")
        }
    }

    /// The lead's review of the scene engine: one rule for a shape's beats, the editor's (`ProjectScenes.beatsProblem`), one
    /// entry per beat of the scene by id, which write_scene and an edit hear in the call's own words, shared with Windows. And
    /// a word cut by hand never makes a beat heard, even where a cut edge keeps 80 ms of it. Each is refused before anything
    /// is made.
    @Test func aShapesBeatsAreTheScenesAndCutWordsDontCount() async throws {
        var project = try Self.project()
        func data(_ ids: [String]) -> JSONValue {
            Self.page { $0["data"] = .object(["9:16": .object(["beats": .array(ids.map { .object(["id": .string($0), "text": .string("HOURS")]) })])]) }
        }
        for ids in [[], ["hours", "minutes"], ["hours", "hours"]] {
            let host = Host()
            let said = await Self.refusal(.writeScene, data(ids), project, host)
            #expect(said == "data/9:16/beats: every beat once, by the ids in beats.", "\(ids): \(said ?? "no refusal")")
            #expect(host.drafts.withLock { $0.isEmpty })
        }
        let edit: JSONValue = .object(["clipId": .string("clip-main"), "set": .array([.object([
            "shape": .string("9:16"), "pointer": .string("/beats"), "value": .array([.object(["id": .string("intro"), "text": .string("HI")])])])])])
        let asset = try #require(project.scenes.first?.asset)
        let host = Host(folders: [asset: ["index.html": Data("<h1>x</h1>".utf8)]]), said = await Self.refusal(.editScene, edit, project, host)
        #expect(said == "data/9:16/beats: every beat once, by the ids in beats.", "\(said ?? "no refusal")")
        #expect(host.drafts.withLock { $0.isEmpty })
        project.edits.cutWordIds += ["w7", "w8"]
        project.edits.cutEdges = ["w7": 3.08]
        let cutHost = Host()
        #expect(await Self.refusal(.writeScene, Self.page, project, cutHost) == "beats/0: none of its words plays in clip clip-two.")
        #expect(cutHost.drafts.withLock { $0.isEmpty })
    }

    /// Decision 3: an edit starts from the project's present scene, so a word and a place the creator changed by hand stay.
    @Test func anEditKeepsWhatWasChangedByHand() async throws {
        var project = try Self.project()
        var scene = try #require(project.scenes.first)
        guard case .object(var variant) = scene.variants["9:16"], case .array(var beats) = variant["beats"],
              case .object(var intro) = beats[0], case .object(var chart) = beats[1] else { Issue.record("fixture"); return }
        intro["text"] = .string("WE DID IT")                                     // a word fixed by hand
        chart["rect"] = .array([80, 1250, 900, 480].map { .number($0) })          // the chart moved by hand
        beats[0] = .object(intro); beats[1] = .object(chart); variant["beats"] = .array(beats)
        scene.variants["9:16"] = .object(variant)
        project.scenes[0] = scene
        let host = Host(folders: [scene.asset: ["index.html": Data("<h1 class=\"big\">x</h1>".utf8), "style.css": Data(".big{}".utf8)]])
        let edit = JSONValue.object(["clipId": .string("clip-main"),
                                     "replace": .array([.object(["file": .string("style.css"), "find": .string(".big{}"), "with": .string(".big{font-size:120px}")])])])
        let answer = try await Self.call(.editScene, edit, project, host)
        let draft = try #require(host.drafts.withLock { $0.first })
        #expect(draft.base == scene.asset && draft.files == ["style.css": ".big{font-size:120px}"] && draft.check == .everything)
        let saved = try #require(answer.project?.scenes.first)
        #expect(saved.variants == scene.variants, "the hand changes stay")
        #expect(host.folders.withLock { $0[saved.asset]?["index.html"] } == Data("<h1 class=\"big\">x</h1>".utf8))
        // A data edit of the chart keeps the hand-fixed word, and checks only the chart's frames, without the values pass.
        let set = JSONValue.object(["clipId": .string("clip-main"),
                                    "set": .array([.object(["shape": .string("9:16"), "pointer": .string("/beats/1/values/3"), "value": .number(12)])])])
        let second = try await Self.call(.editScene, set, try #require(answer.project), host)
        #expect(host.drafts.withLock { $0.last?.check } == .beats(["chart"]))
        #expect(second.project?.scenes.first?.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "text"] == .string("WE DID IT"))
        #expect(second.project?.scenes.first?.variants["9:16"]?[ai: "beats"].aiArray.last?[ai: "rect"] == .array([80, 1250, 900, 480].map { .number($0) }))
        // A value outside the beats can show in every beat: all of them are checked.
        let colors = JSONValue.object(["clipId": .string("clip-main"),
                                       "set": .array([.object(["shape": .string("16:9"), "pointer": .string("/colors/text"), "value": .string("#000000")])])])
        let third = try await Self.call(.editScene, colors, try #require(second.project), host)
        #expect(host.drafts.withLock { $0.last?.check } == .beats(["intro", "chart"]))
        // A new picture may show in any beat: their frames are checked, still without the values pass (lead, step 2).
        let picture = JSONValue.object(["clipId": .string("clip-main"),
                                        "pictures": .array([.object(["id": .string("own-picture-1"), "name": .string("pictures/desk.png")])])])
        _ = try await Self.call(.editScene, picture, try #require(third.project), host)
        #expect(host.drafts.withLock { $0.last?.check } == .beats(["intro", "chart"]))
        #expect(host.drafts.withLock { $0.last?.pictures } == [.init(id: "own-picture-1", name: "pictures/desk.png")])
    }

    @Test func editsAreRefusedInWords() async throws {
        let project = try Self.project()
        let digest = try #require(project.scenes.first?.asset)
        let host = Host(folders: [digest: ["index.html": Data("<b>a</b><b>a</b>".utf8)]])
        func edit(_ fields: [String: JSONValue]) -> JSONValue { .object(["clipId": .string("clip-main")].merging(fields) { a, _ in a }) }
        func replace(_ file: String, _ find: String) -> JSONValue { edit(["replace": .array([.object(["file": .string(file), "find": .string(find), "with": .string("b")])])]) }
        let cases: [(JSONValue, String)] = [
            (.object(["clipId": .string("clip-two"), "captions": .string("hidden")]), "clipId: clip clip-two has no graphics yet; write_scene makes them."),
            (replace("index.html", "<b>a</b>"), "replace/0/find: found more than once in index.html; give more of the text so it is found once."),
            (replace("index.html", "<i>"), "replace/0/find: not in index.html; read_scene gives the file as it is now."),
            (replace("other.js", "a"), "replace/0/file: no such text file in the page; read_scene lists them."),
            (edit(["set": .array([.object(["shape": .string("1:1"), "pointer": .string("/pop"), "value": .number(1)])])]),
             "set/0/shape: the graphics have no 1:1 data."),
            (edit(["set": .array([.object(["shape": .string("9:16"), "pointer": .string("/beats/7/text"), "value": .string("X")])])]),
             "set/0/pointer: /beats/7/text is not in the 9:16 data; read_scene gives the data as it is now."),
            (edit(["set": .array([.object(["shape": .string("9:16"), "pointer": .string("/beats/0/id"), "value": .string("other")])])]),
             "data/9:16/beats: every beat once, by the ids in beats."),
            (edit(["captions": .string("shown")]), "The edit changes nothing."),
        ]
        for (arguments, refusal) in cases {
            #expect(await Self.refusal(.editScene, arguments, project, host) == refusal)
        }
        #expect(host.drafts.withLock { $0.isEmpty })
    }

    /// Decision 4: read_scene gives the files, data and beats, in parts when long, and the pictures the clip may use.
    @Test func readGivesThePageInParts() async throws {
        let project = try Self.project()
        let scene = try #require(project.scenes.first)
        let long = String(repeating: "é", count: SceneTools.partBytes / 2 + 3)    // two bytes a letter, over one part
        let host = Host(folders: [scene.asset: ["index.html": Data("<p>hi</p>".utf8), "big.js": Data(long.utf8)]])
        let all = try await Self.call(.readScene, .object(["clipId": .string("clip-main")]), project, host).result
        let files = all[ai: "scene"][ai: "files"].aiArray
        #expect(files.map { $0[ai: "name"].aiString } == ["big.js", "index.html"])
        #expect(files[0][ai: "text"] == .null && files[0][ai: "more"] != .null && files[1][ai: "text"] == .string("<p>hi</p>"))
        #expect(all[ai: "scene"][ai: "data"] == .object(scene.variants))
        #expect(all[ai: "scene"][ai: "beats"].aiArray.map { $0[ai: "id"].aiString } == ["intro", "chart"])
        #expect(all[ai: "pictures"].aiArray.map { $0[ai: "id"].aiString } == ["own-picture-1"])
        var text = "", offset: JSONValue = .number(0)
        while case .number = offset {
            let part = try await Self.call(.readScene, .object(["clipId": .string("clip-main"), "file": .string("big.js"), "offset": offset]), project, host).result
            text += part[ai: "text"].aiString ?? ""
            offset = part[ai: "nextOffset"]
        }
        #expect(text == long)
        let none = try await Self.call(.readScene, .object(["clipId": .string("clip-two")]), project, host).result
        #expect(none[ai: "scene"] == .null && none[ai: "pictures"].aiArray.count == 1)
    }
}
