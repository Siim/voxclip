import CryptoKit
import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Scene plan package 5, step 3: a page the chat writes is one change row with Keep and Undo, revisable by the same rules,
/// placed on the live project after its check, and what the creator changes by hand survives the next edit.
@Suite(.offlineFixtures) @MainActor struct AgentSceneRowsTests {
    /// A host that keeps folders in memory and says yes, with a hook that runs once while a page is being checked.
    final class PageHost: Sendable {
        let folders = Mutex<[String: [String: Data]]>([:])
        let drafts = Mutex<[SceneDraft]>([])
        let during = Mutex<(@Sendable () async -> Void)?>(nil)
        /// Runs in every check, before the page is stored: a check that takes time, or one that is stopped.
        let slow = Mutex<(@Sendable () async throws -> Void)?>(nil)
        /// Where the person is, as the app would measure it; nil measures nothing.
        let person = Mutex<[ScenePersonNote]?>(nil)
        /// The facts of a track by its digest, as the app would measure them; the digests asked for, in order.
        let music = Mutex<[String: MusicFacts]>([:])
        let measured = Mutex<[String]>([])
        /// What measuring the person throws, if anything.
        let personError = Mutex<(any Error)?>(nil)
        /// Runs once while the person or a track is measured: a read that takes time.
        let measuring = Mutex<(@Sendable () async -> Void)?>(nil)

        init(folders: [String: [String: Data]] = [:]) { self.folders.withLock { $0 = folders } }

        /// The measuring hook, once.
        func takeMeasuring() -> (@Sendable () async -> Void)? {
            measuring.withLock { value in
                let hook = value
                value = nil
                return hook
            }
        }

        var host: HarnessSceneHost {
            var host = HarnessSceneHost(files: { [self] digest in
                guard let files = folders.withLock({ $0[digest] }) else { throw HarnessError.invalid("No folder \(digest).") }
                return files
            }, pictures: { _, _ in [.init(id: "own-picture-1", kind: .own, width: 800, height: 600)] }, make: { [self] draft, _ in
                drafts.withLock { $0.append(draft) }
                let hook = during.withLock { value in
                    let hook = value
                    value = nil
                    return hook
                }
                await hook?()
                if let slow = slow.withLock({ $0 }) { try await slow() }
                var files = draft.base.flatMap { base in folders.withLock { $0[base] } } ?? [:]
                for (name, text) in draft.files { files[name] = Data(text.utf8) }
                let digest = SHA256.hash(data: Data(files.keys.sorted().map { $0 + String(decoding: files[$0]!, as: UTF8.self) }.joined().utf8))
                    .map { String(format: "%02x", $0) }.joined()
                folders.withLock { $0[digest] = files }
                return .made(digest: digest, report: "9:16: Passes.")
            }, person: person.withLock { $0 } == nil ? nil : { @Sendable [self] _, _ in
                await takeMeasuring()?()
                if let error = personError.withLock({ $0 }) { throw error }
                return person.withLock { $0 } ?? []
            })
            host.musicFacts = { @Sendable [self] asset in
                await takeMeasuring()?()
                measured.withLock { $0.append(asset.sha256) }
                guard let facts = music.withLock({ $0[asset.sha256] }) else { throw MusicFactsError.unreadable("no such file") }
                return facts
            }
            return host
        }
    }

    /// The session a test drives, so a script step or the host can read and change its project, and the project as each
    /// request went out. Read and written on the main actor only.
    final class Box: @unchecked Sendable {
        var session: AgentChatSession?
        var seen: [Project] = []
        /// By step: what the creator does while the model writes that step's reply, after its request went out.
        var composing: [Int: @MainActor (AgentChatSession) throws -> Void] = [:]
    }

    static func step(_ tool: String, _ arguments: JSONValue) -> JSONValue {
        .object(["say": .string("Working on the graphics."), "calls": .array([.object(["tool": .string(tool), "args": arguments])]),
                 "done": .bool(false)])
    }

    static let done: JSONValue = .object(["say": .string("Made the graphics: check the words over the chart."), "calls": .array([]),
                                          "done": .bool(true)])

    static func set(_ clip: String, _ pointer: String, _ value: JSONValue) -> JSONValue {
        .object(["clipId": .string(clip), "set": .array([.object(["shape": .string("9:16"), "pointer": .string(pointer), "value": value])])])
    }

    static let replace: JSONValue = .object(["clipId": .string("clip-two"), "replace": .array([.object([
        "file": .string("scene.js"), "find": .string("window.scene = {};"), "with": .string("window.scene = { ready: Promise.resolve() };")])])])

    /// The project as saved, without its chat: what Undo must give back byte for byte.
    static func bytes(_ project: Project) throws -> Data {
        var project = project
        project.agentThread = nil
        return try ProjectJSON.encoder().encode(project)
    }

    /// One request whose steps are `replies`, the scene switch on; `before` gets the project as each request goes out.
    static func send(_ session: AgentChatSession, _ text: String, aim: AgentAim? = nil) async {
        await session.send(.init(text: text, aim: aim))
        if case .approvalRequired(let approval) = session.status {
            await session.respond(to: approval, allow: true)
        }
        await session.waitUntilIdle()
    }

    static func session(_ project: Project, _ host: PageHost, _ replies: [JSONValue], box: Box = Box()) throws -> (AgentChatSession, ScriptedConnector) {
        let connector = ScriptedConnector(script: replies.map { reply in
            { _, model in
                try await MainActor.run {
                    guard let session = box.session else { return }
                    box.seen.append(session.project)
                    try box.composing[box.seen.count - 1]?(session)
                }
                return RawCompletion(object: reply, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
                                           stepBudget: 16, sceneHost: host.host)
        session.context = .init(clipID: "clip-two")
        box.session = session
        return (session, connector)
    }

    static func turn(_ session: AgentChatSession) throws -> AgentTurn { try #require(session.project.agentThread?.turns.last) }

    static func undo(_ project: Project, _ turn: String, _ change: String) throws -> Project {
        try AgentTurns.undo(project, plan: AgentTurns.planUndo(project, turnId: turn, changeId: change), confirmed: true)
    }

    /// Review 5, cause 5: a clip's graphics are part of what its picture is made of, so a page alone changes the clip's
    /// inputs (the editor refreshes its preview), and a page on another clip doesn't.
    @Test func aPageAloneChangesItsClipsInputsAndNoOtherClips() throws {
        let project = try SceneToolCallTests.project()
        let scene = ProjectScene(id: "scene-2", clipId: "clip-two", title: "Hours", asset: String(repeating: "a", count: 64), layers: [.front],
                                 captions: .shown, beats: [.init(id: "hours", name: "Hours", firstWordId: "w7", lastWordId: "w8")],
                                 variants: ["9:16": .object(["beats": .array([.object(["id": .string("hours"), "text": .string("HOURS")])])])])
        let added = try ProjectScenes.apply(.add(scene), to: project).project
        var longer = scene
        longer.variants["9:16"] = .object(["beats": .array([.object(["id": .string("hours"), "text": .string("HOURS SAVED")])])])
        let edited = try ProjectScenes.apply(.replace(longer), to: added).project
        #expect(!AgentChatSession.clipInputsMatch(project, added, clipID: "clip-two"), "adding a page")
        #expect(!AgentChatSession.clipInputsMatch(added, edited, clipID: "clip-two"), "editing it")
        #expect(AgentChatSession.clipInputsMatch(project, added, clipID: "clip-main"), "another clip's page")
        #expect(!AgentChatSession.proposalInputsMatch(added, edited))
        #expect(!AgentChatSession.clipInputsMatch(added, edited, clipID: nil))
    }

    /// Decision 2 and the lead's decision 3: one row a step, small patches (the whole entry only for a new scene, one value's
    /// path for an edit of one value), and Undo after each step gives the bytes from before it.
    @Test func eachPageIsOneRowAndUndoGivesTheBytesFromBefore() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try SceneToolCallTests.project(), host = PageHost(), box = Box()
            let (session, _) = try Self.session(project, host, [
                Self.step("write_scene", SceneToolCallTests.page), Self.step("edit_scene", Self.set("clip-two", "/beats/0/text", .string("HOURS SAVED"))),
                Self.step("edit_scene", Self.replace), Self.done,
            ], box: box)
            await Self.send(session, "Put the hours on screen.")
            let turn = try Self.turn(session)
            try #require(turn.changes.count == 3)
            #expect(turn.changes.map(\.label) == Array(repeating: "Graphics: 1 moment", count: 3))
            #expect(turn.changes.allSatisfy { $0.clipId == "clip-two" && $0.state == .applied })
            #expect(turn.changes.map { $0.patch.map(\.path) } == [["/scenes[id=scene-2]"],
                                                                  ["/scenes[id=scene-2]/variants/9:16/beats[id=hours]/text"],
                                                                  ["/scenes[id=scene-2]/asset"]])
            #expect(turn.changes[1].patch.first?.before == .string("HOURS") && turn.changes[1].patch.first?.after == .string("HOURS SAVED"))
            let states = box.seen
            try #require(states.count == 4)
            var undone = session.project
            for (index, change) in turn.changes.enumerated().reversed() {
                undone = try Self.undo(undone, turn.id, change.id)
                #expect(try Self.bytes(undone) == Self.bytes(states[index]), "Undo of step \(index + 1) gives the bytes from before it")
            }
            #expect(try Self.bytes(undone) == Self.bytes(project))
            let kept = try AgentTurns.keep(session.project, turnId: turn.id)
            #expect(kept.scenes == session.project.scenes)
            #expect(kept.agentThread?.turns.last?.changes.allSatisfy { $0.state == .applied } == true)
        }
    }

    /// The lead's decision 3: how big the project gets after a scene and ten edits of one value.
    @Test func aSceneAndTenEditsStaySmall() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try SceneToolCallTests.project(), host = PageHost(), box = Box()
            let edits = (1...10).map { Self.step("edit_scene", Self.set("clip-two", "/beats/0/rect/1", .number(Double(700 + $0)))) }
            let (session, _) = try Self.session(project, host, [Self.step("write_scene", SceneToolCallTests.page)] + edits + [Self.done],
                                                box: box)
            await Self.send(session, "Put the hours on screen.")
            let turn = try Self.turn(session)
            try #require(turn.changes.count == 11)
            #expect(turn.changes.dropFirst().allSatisfy { $0.patch.map(\.path) == ["/scenes[id=scene-2]/variants/9:16/beats[id=hours]/rect"] })
            let states = box.seen
            let before = try ProjectJSON.encoder().encode(states[0]).count
            let scene = try ProjectJSON.encoder().encode(states[1]).count
            let all = try ProjectJSON.encoder().encode(session.project).count
            print("SCENE-SIZE before \(before) B, after the scene \(scene) B, after ten edits \(all) B, \((all - scene) / 10) B an edit")
            #expect((all - scene) / 10 < 1_500, "an edit of one value is a small patch")
        }
    }

    /// The lead's point 2 of step 3: the finished scene goes on the live project. A hand change of the clip's graphics during
    /// the check refuses the edit; a removed clip or cut words refuse it; any other change made meanwhile stays.
    @Test func theSceneIsPlacedOnTheLiveProject() async throws {
        try await AgentScenes.$override.withValue(true) {
            @MainActor func run(_ call: JSONValue, tool: String = "write_scene", aim: AgentAim? = nil,
                                change: @escaping @Sendable @MainActor (inout Project) -> Void) async throws -> (AgentChatSession, [LLMRequest]) {
                let host = PageHost(), box = Box()
                let (session, connector) = try Self.session(try SceneToolCallTests.project(), host, [Self.step(tool, call), Self.done], box: box)
                host.during.withLock { $0 = { await MainActor.run { guard let session = box.session else { return }
                    var live = session.project
                    change(&live)
                    session.updateProject(live)
                } } }
                await Self.send(session, "Put the hours on screen.", aim: aim)
                return (session, await connector.requests)
            }
            // Sent from the clip it edits: a request sent from clip-two writes only there (review 5, cause 1).
            let (handEdited, handRequests) = try await run(Self.set("clip-main", "/beats/0/text", .string("NEW")), tool: "edit_scene",
                                                           aim: .clip("clip-main")) {
                $0.scenes[0].title = "Renamed by hand"
            }
            #expect(handRequests.last?.instruction.contains(SceneTools.changedWhileChecked) == true)
            let handTurn = try Self.turn(handEdited)
            #expect(handEdited.project.scenes[0].title == "Renamed by hand" && handTurn.changes.isEmpty)

            let (removed, removedRequests) = try await run(SceneToolCallTests.page) { project in
                project.edits.clips.removeAll { $0.id == "clip-two" }
            }
            #expect(removedRequests.last?.instruction.contains(SceneTools.clipRemoved) == true)
            #expect(!removed.project.scenes.contains { $0.clipId == "clip-two" })

            let (cut, cutRequests) = try await run(SceneToolCallTests.page) { $0.edits.cutWordIds += ["w7", "w8"] }
            #expect(cutRequests.last?.instruction.contains("The words changed while the page was checked: beats/0: none of its words plays in clip clip-two.") == true)
            #expect(!cut.project.scenes.contains { $0.clipId == "clip-two" })

            let (renamed, _) = try await run(SceneToolCallTests.page) { $0.title = "Renamed meanwhile" }
            #expect(renamed.project.title == "Renamed meanwhile", "what changed during the check stays")
            #expect(renamed.project.scenes.contains { $0.clipId == "clip-two" })
            #expect(try Self.turn(renamed).changes.count == 1)
        }
    }

    /// Decision 2: a graphics row is revisable by the same rules. Aimed at it, the next pages replace it (each step its
    /// next version) instead of adding rows; Undo of the revised row gives the project from before the first page. Aimed at
    /// another row, a page is outside the aim.
    @Test func aRequestAimedAtTheGraphicsRowRevisesIt() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try SceneToolCallTests.project(), host = PageHost()
            let (session, connector) = try Self.session(project, host, [
                Self.step("write_scene", SceneToolCallTests.page), Self.done,
                Self.step("edit_scene", Self.set("clip-two", "/beats/0/text", .string("HOURS SAVED"))),
                Self.step("edit_scene", Self.set("clip-two", "/beats/0/rect/1", .number(720))), Self.done,
                Self.step("write_scene", SceneToolCallTests.page), Self.done,
            ])
            await Self.send(session, "Put the hours on screen.")
            let first = try Self.turn(session)
            let row = try #require(first.changes.first)
            await Self.send(session, "Say hours saved, a bit lower.", aim: .change(first.id, change: row.id))
            let thread = try #require(session.project.agentThread)
            let revised = try #require(thread.turns.first { $0.id == first.id }?.changes.first)
            #expect(thread.turns.last?.changes.isEmpty == true, "the revision adds no row")
            #expect(revised.id == row.id && revised.version == 3 && revised.label == "Graphics: 1 moment")
            #expect(revised.patch.map(\.path) == ["/scenes[id=scene-2]"])
            let scene = try #require(session.project.scenes.first { $0.clipId == "clip-two" })
            #expect(scene.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "text"] == .string("HOURS SAVED"))
            #expect(scene.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "rect"].aiArray[1] == .number(720))
            #expect(try Self.bytes(Self.undo(session.project, first.id, row.id)) == Self.bytes(project))

            let before = session.project
            await Self.send(session, "Add graphics here.", aim: .change("t1", change: "captions"))
            #expect(await connector.requests.last?.instruction.contains(AgentAimBounds.changeRefusal) == true)
            #expect(session.project.scenes == before.scenes)
        }
    }

    /// Decision 3 and 4: a word and a place the creator changed by hand survive the next edit_scene, and read_scene says
    /// what was changed by hand, as edit_scene's `set` names it.
    @Test func handChangesSurviveAndReadSaysWhatChanged() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try SceneToolCallTests.project(), host = PageHost()
            let (session, connector) = try Self.session(project, host, [
                Self.step("write_scene", SceneToolCallTests.page), Self.done,
                Self.step("read_scene", .object(["clipId": .string("clip-two")])), Self.step("edit_scene", Self.replace), Self.done,
            ])
            await Self.send(session, "Put the hours on screen.")
            var edited = session.project
            let index = try #require(edited.scenes.firstIndex { $0.clipId == "clip-two" })
            guard case .object(var variant) = edited.scenes[index].variants["9:16"], case .array(var beats) = variant["beats"],
                  case .object(var beat) = beats[0] else { Issue.record("the page's data"); return }
            beat["text"] = .string("WE DID IT")
            beat["rect"] = .array([80, 650, 900, 320].map { .number($0) })
            beats[0] = .object(beat); variant["beats"] = .array(beats)
            edited.scenes[index].variants["9:16"] = .object(variant)
            session.updateProject(try AgentTurns.logHandEdit(from: session.project, to: edited, undoName: "Edit graphics", target: "clip-two",
                                                             at: Date(timeIntervalSince1970: 1_800_000_000)))
            let read = try await SceneTools.call(.readScene, arguments: .object(["clipId": .string("clip-two")]), project: session.project,
                                                 shared: SharedResources.locate(), host: host.host)
            let changes = read.result[ai: "scene"][ai: "changedByHand"].aiArray
            #expect(changes.contains(.object(["shape": .string("9:16"), "pointer": .string("/beats/0/text"),
                                              "was": .string("HOURS"), "now": .string("WE DID IT")])))
            #expect(changes.contains(.object(["shape": .string("9:16"), "pointer": .string("/beats/0/rect"),
                                              "was": .array([60, 700, 960, 300].map { .number($0) }),
                                              "now": .array([80, 650, 900, 320].map { .number($0) })])))
            await Self.send(session, "Make the page load faster.")
            #expect(await connector.requests.contains { $0.instruction.contains("changedByHand") })
            let after = try #require(session.project.scenes.first { $0.clipId == "clip-two" })
            #expect(after.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "text"] == .string("WE DID IT"))
            #expect(after.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "rect"] == .array([80, 650, 900, 320].map { .number($0) }))
            #expect(try Self.turn(session).changes.map { $0.patch.map(\.path) } == [["/scenes[id=scene-2]/asset"]])
        }
    }

    /// The lead's review of the scene engine: removing a clip by hand removes its graphics in the same step, so the hand
    /// edit's event carries both, and the chat's Undo beside it brings the clip back with its graphics. Both ways a removal
    /// is logged: the graphics a request wrote are watched (clip-two), and the clip open while a request waits is logged
    /// with its own graphics from before the chat (clip-main).
    @Test(arguments: [false, true])
    func aClipRemovedByHandComesBackWithItsGraphics(open: Bool) async throws {
        try await AgentScenes.$override.withValue(true) {
            let (session, _) = try Self.session(try SceneToolCallTests.project(), PageHost(), [Self.step("write_scene", SceneToolCallTests.page), Self.done])
            await Self.send(session, "Put the hours on screen.")
            let before = session.project
            let clip = open ? "clip-main" : "clip-two"
            let scene = try #require(before.scenes.first { $0.clipId == clip })
            // The editor's removal: the clip, and with it everything of the clip's own, its graphics too.
            var removed = before
            try removed.applyEditing(.removeClip(id: clip))
            #expect(!removed.scenes.contains { $0.clipId == clip })
            let logged = try AgentTurns.logHandEdit(from: before, to: removed, undoName: "Remove clip", target: clip,
                                                    at: Date(timeIntervalSince1970: 1_800_000_000), openClipID: open ? clip : nil)
            let turn = try #require(logged.agentThread?.turns.last { $0.state != .queued })
            let index = try #require(turn.events.lastIndex { $0.kind == .hand })
            let paths = (turn.events[index].patch ?? []).map(\.path)
            #expect(paths.contains("/edits/clips[id=\(clip)]") && paths.contains("/scenes[id=\(scene.id)]"), "\(paths)")
            let undone = try AgentTurns.undoHandEdit(logged, turnId: turn.id, at: index, event: turn.events[index])
            #expect(undone.edits.clips.map(\.id) == before.edits.clips.map(\.id))
            #expect(undone.scenes == before.scenes)
        }
    }

    /// Review 5, cause 1 (finding 1): a read writes back nothing but its own step. A word the creator cuts while read_scene
    /// measures the person, or while music_facts measures the track, stays cut.
    @Test(arguments: ["read_scene", "music_facts"])
    func aReadWritesBackOnlyItsOwnStep(tool: String) async throws {
        try await AgentScenes.$override.withValue(true) {
            let host = try AgentSceneMusicTests.host(), box = Box()
            host.person.withLock { $0 = [] }
            let (session, _) = try Self.session(try AgentSceneMusicTests.project(), host,
                                                [Self.step(tool, .object(["clipId": .string("clip-two")])), Self.done], box: box)
            host.measuring.withLock { $0 = { await MainActor.run {
                guard let session = box.session else { return }
                var live = session.project
                live.edits.cutWordIds.append("w7")
                session.updateProject(live)
            } } }
            await Self.send(session, "Where can the graphics go?")
            #expect(session.project.edits.cutWordIds.contains("w7"), "the cut made during the read stays")
            #expect(try Self.turn(session).steps.first?.tool == tool && Self.turn(session).steps.first?.ok == true)
        }
    }

    /// Review 5, cause 1 (finding 3): a write rests on what the model last read or wrote of its clip. A chart the creator adds
    /// by hand after read_scene, while the model writes its page, refuses the page before it is checked, and the chart stays;
    /// music the creator changes after the read refuses a moment the same way, before the track is measured.
    @Test func aChangeSinceTheReadRefusesTheWriteBeforeItIsChecked() async throws {
        try await AgentScenes.$override.withValue(true) {
            let read = Self.step("read_scene", .object(["clipId": .string("clip-two")]))
            let chart = ProjectScene(id: "scene-hand", clipId: "clip-two", title: "My new chart", asset: String(repeating: "c", count: 64),
                                     layers: [.front], captions: .shown, beats: [.init(id: "chart", name: "Chart", firstWordId: "w9", lastWordId: "w10")],
                                     variants: ["9:16": .object(["beats": .array([.object(["id": .string("chart")])])])])
            let pageHost = try AgentSceneMusicTests.host(), pageBox = Box()
            pageBox.composing[1] = { session in session.updateProject(try ProjectScenes.apply(.add(chart), to: session.project).project) }
            let (page, pageConnector) = try Self.session(try AgentSceneMusicTests.project(), pageHost,
                                                         [read, Self.step("write_scene", SceneToolCallTests.page), Self.done], box: pageBox)
            await Self.send(page, "Put the hours on screen.")
            #expect(await pageConnector.requests.last?.instruction.contains(SceneTools.changedSinceRead) == true)
            #expect(pageHost.drafts.withLock { $0 }.isEmpty, "never checked")
            #expect(page.project.scenes.filter { $0.clipId == "clip-two" }.map(\.title) == ["My new chart"])
            #expect(try Self.turn(page).changes.isEmpty)

            let musicHost = try AgentSceneMusicTests.host(), musicBox = Box()
            musicBox.composing[1] = { session in
                var live = session.project
                live.music[0].gainDb = -12
                session.updateProject(live)
            }
            let (music, musicConnector) = try Self.session(try AgentSceneMusicTests.project(), musicHost,
                                                           [read, Self.step("place_music_moment", AgentSceneMusicTests.moment("w7", 10)), Self.done],
                                                           box: musicBox)
            await Self.send(music, "Put the music's strongest moment on 'saves'.")
            #expect(await musicConnector.requests.last?.instruction.contains(SceneTools.changedSinceRead) == true)
            #expect(musicHost.measured.withLock { $0 }.isEmpty, "never measured")
            #expect(music.project.music.map(\.gainDb) == [-12] && music.project.music.first?.startOffsetSeconds == 0)
            #expect(try Self.turn(music).changes.isEmpty)
        }
    }

    /// Review 5, cause 1 (finding 9): a request aimed at one clip writes only there. Aimed at clip-main, a page and a music
    /// moment for clip-two are refused before anything is made or measured, and clip-two's music stays where it was. A
    /// request that aims at no clip stays free to choose.
    @Test func aWriteLandsOnlyOnTheAimedClip() async throws {
        try await AgentScenes.$override.withValue(true) {
            let steps = [Self.step("write_scene", SceneToolCallTests.page), Self.step("place_music_moment", AgentSceneMusicTests.moment("w7", 9)), Self.done]
            let project = try AgentSceneMusicTests.project(), host = try AgentSceneMusicTests.host()
            let (aimed, connector) = try Self.session(project, host, steps)
            await Self.send(aimed, "Change just clip one.", aim: .clip("clip-main"))
            let requests = await connector.requests
            try #require(requests.count == 3)
            for request in requests.dropFirst() {
                #expect(request.instruction.contains("Outside what the creator pointed at (Clip 1). Change only inside it, or ask."))
            }
            #expect(host.drafts.withLock { $0 }.isEmpty && host.measured.withLock { $0 }.isEmpty)
            #expect(MusicProject.entry(for: "clip-two", in: aimed.project) == MusicProject.entry(for: "clip-two", in: project))
            #expect(!aimed.project.scenes.contains { $0.clipId == "clip-two" })
            #expect(try Self.turn(aimed).changes.isEmpty)

            // As the composer sends from Full Take: aimed at no clip.
            let (free, _) = try Self.session(project, try AgentSceneMusicTests.host(), steps)
            free.context = .init(clipID: nil)
            await Self.send(free, "Put the hours on screen.", aim: .clip(nil))
            #expect(try Self.turn(free).changes.map(\.clipId) == ["clip-two", "clip-two"])
        }
    }

    /// Review 5, cause 1 (finding 13): a page is placed only on the clip it was checked on. The output turned to 16:9, or a
    /// cut of one of its beat's two words, while the page is checked refuses it, so no answer reports an old shape or an old
    /// time as current; a cut in another clip's words or a new clip title refuses nothing.
    @Test func aPageIsPlacedOnlyOnWhatItWasCheckedOn() async throws {
        try await AgentScenes.$override.withValue(true) {
            @MainActor func run(_ change: @escaping @Sendable @MainActor (inout Project) -> Void) async throws -> (AgentChatSession, [LLMRequest]) {
                let host = PageHost(), box = Box()
                let (session, connector) = try Self.session(try SceneToolCallTests.project(), host,
                                                            [Self.step("write_scene", SceneToolCallTests.page), Self.done], box: box)
                host.during.withLock { $0 = { await MainActor.run {
                    guard let session = box.session else { return }
                    var live = session.project
                    change(&live)
                    session.updateProject(live)
                } } }
                await Self.send(session, "Put the hours on screen.")
                return (session, await connector.requests)
            }
            typealias Change = @Sendable @MainActor (inout Project) -> Void
            let refused: [(String, Change)] = [("16:9", { $0.export.aspect = .landscape }), ("a cut of w7", { $0.edits.cutWordIds.append("w7") })]
            for (name, change) in refused {
                let (session, requests) = try await run(change)
                #expect(requests.last?.instruction.contains(SceneTools.changedWhileChecked) == true, "\(name)")
                #expect(!session.project.scenes.contains { $0.clipId == "clip-two" }, "\(name)")
            }
            let kept: [(String, Change)] = [("a cut in clip-main only", { $0.edits.cutWordIds.append("w2") }),
                                            ("a clip title", { $0.edits.clips[1].title = "Renamed clip" })]
            for (name, change) in kept {
                let (session, _) = try await run(change)
                #expect(session.project.scenes.contains { $0.clipId == "clip-two" }, "\(name)")
                #expect(try Self.turn(session).changes.count == 1, "\(name)")
            }
        }
    }

    /// Review 5, cause 4 (finding 4): a clip removed by hand is logged with everything the same edit removed because it
    /// belonged to the clip, so the chat's Undo beside it brings back the clip's music, effects, controls and motion with
    /// its graphics. Clip-two had all four before the chat wrote its page.
    @Test func aClipRemovedByHandComesBackWithEverythingOfItsOwn() async throws {
        try await AgentScenes.$override.withValue(true) {
            var project = try AgentSceneMusicTests.project()
            var effect = project.clipEffects[0]
            effect.id = "fx-two"
            effect.clipId = "clip-two"
            project.clipEffects.append(effect)
            var controls = ProjectClipControls(clipId: "clip-two")
            controls.gainDb = -3
            project.clipControls.append(controls)
            project.motionCues.append(MotionCue(id: "cue-two", clipID: "clip-two", sourceStart: 3, sourceEnd: 4))
            let (session, _) = try Self.session(project, PageHost(), [Self.step("write_scene", SceneToolCallTests.page), Self.done])
            await Self.send(session, "Put the hours on screen.")
            let before = session.project
            try #require(before.scenes.contains { $0.clipId == "clip-two" })
            var removed = before
            try removed.applyEditing(.removeClip(id: "clip-two"))
            #expect(removed.music.isEmpty && !removed.clipEffects.contains { $0.id == "fx-two" } && removed.clipControls.isEmpty
                    && removed.motionCues.isEmpty)
            let logged = try AgentTurns.logHandEdit(from: before, to: removed, undoName: "Remove clip", target: "clip-two",
                                                    at: Date(timeIntervalSince1970: 1_800_000_000))
            let turn = try #require(logged.agentThread?.turns.last { $0.state != .queued })
            let index = try #require(turn.events.lastIndex { $0.kind == .hand })
            let undone = try AgentTurns.undoHandEdit(logged, turnId: turn.id, at: index, event: turn.events[index])
            #expect(undone.music == before.music, "the music: \(undone.music.count) of \(before.music.count)")
            #expect(undone.clipEffects == before.clipEffects)
            #expect(undone.clipControls == before.clipControls)
            #expect(undone.motionCues == before.motionCues)
            #expect(undone.scenes == before.scenes && undone.edits.clips.map(\.id) == before.edits.clips.map(\.id))
        }
    }

    /// Review 5, cause 4 (finding 11): a page's files and layers and the data drawn with them go together. Undo of the
    /// script takes the text written on it along, as dependent rows do, and Redo of that text waits for its script.
    @Test func aPagesScriptAndTheDataWrittenOnItUndoAndRedoTogether() async throws {
        try await AgentScenes.$override.withValue(true) {
            let (session, _) = try Self.session(try SceneToolCallTests.project(), PageHost(), [
                Self.step("write_scene", SceneToolCallTests.page), Self.step("edit_scene", Self.replace),
                Self.step("edit_scene", Self.set("clip-two", "/beats/0/text", .string("HOURS SAVED"))), Self.done,
            ])
            await Self.send(session, "Put the hours on screen.")
            let turn = try Self.turn(session)
            try #require(turn.changes.count == 3)
            let written = session.project
            let (page, script, text) = (turn.changes[0], turn.changes[1], turn.changes[2])
            let plan = try AgentTurns.planUndo(written, turnId: turn.id, changeId: script.id)
            #expect(plan.dependants.map(\.changeId) == [text.id], "the text written on the script")
            let undone = try AgentTurns.undo(written, plan: plan, confirmed: true)
            let scene = try #require(undone.scenes.first { $0.clipId == "clip-two" })
            let first = try #require(session.project.agentThread?.turns.last?.changes[0].patch.first?.after[ai: "asset"].aiString)
            #expect(scene.asset == first && scene.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "text"] == .string("HOURS"))
            #expect(throws: AgentTurns.Refusal.self, "the text waits for its script") {
                try AgentTurns.redo(undone, turnId: turn.id, changeId: text.id)
            }
            let redone = try AgentTurns.redo(try AgentTurns.redo(undone, turnId: turn.id, changeId: script.id), turnId: turn.id, changeId: text.id)
            #expect(redone.scenes == written.scenes)
            #expect(try AgentTurns.planUndo(written, turnId: turn.id, changeId: page.id).dependants.map(\.changeId) == [script.id, text.id])
        }
    }

    /// Review 5, cause 4 (later point 2): a new page never takes an id still in the history, so Redo of an undone page
    /// can't meet a newer page under its id.
    @Test func aNewPageNeverTakesAnIdStillInTheHistory() async throws {
        try await AgentScenes.$override.withValue(true) {
            let (session, _) = try Self.session(try SceneToolCallTests.project(), PageHost(), [
                Self.step("write_scene", SceneToolCallTests.page), Self.done, Self.step("write_scene", SceneToolCallTests.page), Self.done,
            ])
            await Self.send(session, "Put the hours on screen.")
            let first = try Self.turn(session)
            let id = try #require(session.project.scenes.first { $0.clipId == "clip-two" }?.id)
            session.updateProject(try Self.undo(session.project, first.id, first.changes[0].id))
            #expect(!session.project.scenes.contains { $0.clipId == "clip-two" })
            await Self.send(session, "Put the hours on screen again.")
            let again = try #require(session.project.scenes.first { $0.clipId == "clip-two" }?.id)
            #expect(again != id, "\(again) is the undone page's id")
        }
    }

    /// Review 5, cause 3 (later point 4): a quick edit that removes a beat or reorders the beats checks every beat left,
    /// never "nothing drawn changed": the groups the page is drawn in, or the order a page reads its beats in, changed.
    @Test func removedOrReorderedBeatsAreAChange() async throws {
        try await AgentScenes.$override.withValue(true) {
            let project = try SceneToolCallTests.project(), host = PageHost()
            func beatsData(_ ids: [String], shape: String) throws -> JSONValue {
                let all = try #require(project.scenes[0].variants[shape]?[ai: "beats"].aiArray)
                return .array(ids.compactMap { id in all.first { $0[ai: "id"].aiString == id } })
            }
            func beats(_ ids: [String]) -> JSONValue {
                .array(ids.compactMap { id in project.scenes[0].beats.first { $0.id == id } }.map { beat in
                    .object(["id": .string(beat.id), "name": .string(beat.name), "firstWordId": .string(beat.firstWordId),
                             "lastWordId": .string(beat.lastWordId), "startOffset": .number(beat.startOffset), "endOffset": .number(beat.endOffset)])
                })
            }
            for (name, ids) in [("a removed beat", ["intro"]), ("reordered beats", ["chart", "intro"])] {
                let arguments: JSONValue = .object(["clipId": .string("clip-main"), "beats": beats(ids),
                                                    "set": .array(try ["9:16", "16:9"].map { shape in
                                                        .object(["shape": .string(shape), "pointer": .string("/beats"), "value": try beatsData(ids, shape: shape)])
                                                    })])
                _ = try await SceneTools.call(.editScene, arguments: arguments, project: project, shared: SharedResources.locate(), host: host.host)
                #expect(host.drafts.withLock { $0.last?.check } == .beats(Set(ids)), "\(name)")
            }
        }
    }

    /// Review 5, cause 6 (finding 16): a measurement that fails says why in the finished look's words, a missing recording
    /// by its place, never by its label, which can be the file's own name.
    @Test func aFailedMeasurementNeverNamesARecording() async throws {
        try await AgentScenes.$override.withValue(true) {
            let host = PageHost()
            host.person.withLock { $0 = [] }
            host.personError.withLock { $0 = VoxClipError.recordingMissing("Holiday at Grandma's.MOV") }
            let answer = try await SceneTools.call(.readScene, arguments: .object(["clipId": .string("clip-two")]), project: try SceneToolCallTests.project(),
                                                   shared: SharedResources.locate(), host: host.host)
            #expect(answer.result[ai: "personUnmeasured"] == .string("Where the person is wasn't measured: A recording of the clip is missing. Relink it in VoxClip."))
        }
    }
}
